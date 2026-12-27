/** Module that defines how $(REF Process.execute, theprocess, process) waits
  * for the process it runs.
  **/
module theprocess.wait_strategy;

version(Posix):

private import core.time: Duration, MonoTime;


/** Check that type can be used as wait strategy for `Process.execute`.
  *
  * `execute` starts the process and collects its output, and the strategy
  * only defines how to wait in the meantime. This allows, for example,
  * to let other fibers run instead of blocking the thread.
  *
  * A wait strategy must provide the following `@safe` methods:
  *
  * - `bool waitReadable(int fd, Duration timeout)` - wait until reading from
  *   the `fd` will not block (there is data, or the other end is closed).
  *   Returns true if `fd` is ready and false if timeout is reached.
  *   The `fd` is a pipe, not a socket, and it is owned by the caller.
  *   The timeout is `Duration.max` when there is no time limit.
  * - `void sleep(Duration duration)` - pause for the specified time.
  *   It is used to wait for exit of the process that has closed its output.
  *
  * If one of these methods throws, then the process is killed, and the
  * exception is propagated to the caller of `execute`.
  **/
enum bool isWaitStrategy(WS) = is(typeof((WS ws) @safe {
    bool ready = ws.waitReadable(int.init, Duration.init);
    ws.sleep(Duration.init);
}));


/** Wait strategy that blocks the current thread.
  **/
@safe struct PollWaitStrategy {
    /// Block the thread until `fd` is ready for read or timeout is reached.
    bool waitReadable(int fd, Duration timeout) @trusted {
        import core.stdc.errno: errno, EINTR;
        import core.sys.posix.poll: poll, pollfd, POLLIN;
        import std.algorithm.comparison: clamp;
        import std.exception: errnoEnforce;

        auto pfd = pollfd(fd, POLLIN);
        immutable start = MonoTime.currTime;
        while (true) {
            // Subtracting the elapsed time, instead of computing a deadline,
            // cannot overflow when timeout is Duration.max.
            immutable remaining = timeout - (MonoTime.currTime - start);

            // Round up to not spin when less than a millisecond is left
            immutable ms = remaining <= Duration.zero ?
                0 : clamp(remaining.total!"msecs", 0, int.max - 1) + 1;

            immutable res = poll(&pfd, 1, cast(int) ms);
            if (res > 0)
                return true;
            errnoEnforce(
                res == 0 || errno == EINTR,
                "Cannot wait for the output of the process");
            if (remaining <= Duration.zero)
                return false;
        }
    }

    /// Block the thread for specified time
    void sleep(Duration duration) @trusted {
        import core.thread: Thread;
        Thread.sleep(duration);
    }
}

static assert(isWaitStrategy!PollWaitStrategy);
