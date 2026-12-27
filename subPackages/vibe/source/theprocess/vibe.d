/** Module that allows to execute processes in vibe.d applications
  * without blocking other fibers.
  *
  * Available only on Posix.
  *
  * Examples:
  * ---
  * import theprocess;
  * import theprocess.vibe;
  *
  * auto result = Process("my-program")
  *     .execute(ws: VibeWaitStrategy(), timeout: 30.seconds)
  *     .ensureOk;
  * ---
  **/
module theprocess.vibe;

version(Posix):

private import core.time: Duration, MonoTime, msecs, usecs;
private import std.algorithm.comparison: min;

private static import vibe.core.core;

private import theprocess.wait_strategy: isWaitStrategy, PollWaitStrategy;


/** Wait strategy for `Process.execute` that lets other fibers run while
  * the current one waits for the process.
  *
  * If the task that waits is interrupted, then the process is killed.
  **/
@safe struct VibeWaitStrategy {
    /* FileDescriptorEvent of vibe.d cannot be used here: it checks readiness
     * via recv, that fails for pipes. Thus, the state of the pipe is checked
     * periodically.
     */

    /// Suspend the fiber until `fd` is ready for read or timeout is reached.
    bool waitReadable(int fd, Duration timeout) {
        immutable start = MonoTime.currTime;
        auto pause = 1.msecs;
        while (true) {
            // Yield even if there is data already, otherwise a process that
            // writes all the time would not let other fibers run.
            vibe.core.core.yield();

            if (PollWaitStrategy().waitReadable(fd, Duration.zero))
                return true;

            immutable elapsed = MonoTime.currTime - start;
            if (elapsed >= timeout)
                return false;

            // The event loop rounds timers up to milliseconds, that is too
            // long for a process that is in the middle of writing its output.
            if (elapsed < 300.usecs)
                continue;

            vibe.core.core.sleep(min(pause, timeout - elapsed));
            pause = min(pause * 2, 16.msecs);
        }
    }

    /// Suspend the fiber for specified time
    void sleep(Duration duration) {
        vibe.core.core.sleep(duration);
    }
}

static assert(isWaitStrategy!VibeWaitStrategy);


version(unittest) {
    /// Run the test in a task, and rethrow its failure.
    private void runInTask(void delegate() @safe test) @trusted {
        import vibe.core.core: exitEventLoop, runEventLoop, runTask;

        Throwable failure;
        runTask(() nothrow {
            try
                test();
            catch (Throwable e)
                failure = e;
            exitEventLoop();
        });
        runEventLoop();
        if (failure)
            throw failure;
    }

    /// Count how many times another task was able to run during the action.
    private int countTicks(void delegate() @safe action) @safe {
        import vibe.core.core: runTask, sleep;

        int ticks;
        bool stop;
        auto ticker = runTask(() nothrow {
            try {
                while (!stop) {
                    sleep(10.msecs);
                    ticks++;
                }
            } catch (Exception e)
                assert(0, e.msg);
        });
        scope(exit) {
            stop = true;
            ticker.joinUninterruptible();
        }
        action();
        return ticks;
    }
}


/// Test that other tasks run while the process is executed
@safe unittest {
    import core.time: seconds;

    import unit_threaded.assertions;

    import theprocess: Process, ProcessTimeoutException;

    runInTask({
        // Process that is silent most of the time
        countTicks({
            auto result = Process("sh")
                .withArgs("-c", "sleep 0.3; echo out; exit 3")
                .execute(VibeWaitStrategy(), 30.seconds);
            result.status.should == 3;
            result.output.should == "out\n";
        }).shouldBeGreaterThan(5);

        // Process that has closed its output
        countTicks({
            Process("sh")
                .withArgs("-c", "exec >&- 2>&-; sleep 0.3; exit 5")
                .execute(VibeWaitStrategy())
                .status.should == 5;
        }).shouldBeGreaterThan(5);

        // Process that writes all the time
        countTicks({
            Process("yes")
                .execute(VibeWaitStrategy(), 300.msecs, 4)
                .shouldThrow!ProcessTimeoutException;
        }).shouldBeGreaterThan(5);
    });
}


/// Test that process is killed when the task is interrupted
@safe unittest {
    import core.time: seconds;
    import std.conv: to;
    import std.string: endsWith, strip;

    import thepath: createTempPath;
    import unit_threaded.assertions;
    import vibe.core.core: runTask, sleep;
    import vibe.core.task: InterruptException, Task;

    import theprocess: Process, isProcessRunning;

    auto temp_root = createTempPath();
    scope(exit) temp_root.remove();
    auto pid_path = temp_root.join("pid");

    runInTask({
        auto executor = Task.getThis();
        runTask(() nothrow {
            try {
                while (!pid_path.exists || !pid_path.readFileText.endsWith("\n"))
                    sleep(10.msecs);
            } catch (Exception e)
                assert(0, e.msg);
            executor.interrupt();
        });

        Process("sh")
            .withArgs("-c", `echo $$ > "$0"; exec sleep 10`, pid_path.toString)
            .execute(VibeWaitStrategy(), 5.seconds)
            .shouldThrow!InterruptException;
        isProcessRunning(pid_path.readFileText.strip.to!int).shouldBeFalse;
    });
}
