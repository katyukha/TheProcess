/** Module that defines exceptions that may be thrown when dealing with
  * processes spawned by this library.
  **/
module theprocess.exception;

private import theprocess.process: Process, ProcessResult;


/** Exception to be raise by Process struct
  *
  * The messages composed by this library do not contain values of environment
  * variables, and the masked values in them are replaced by `***`.
  * The data attached to the exception is not masked.
  **/
class ProcessException : Exception
{
    /** Configuration of the process that caused this exception.
      *
      * It is `Process.init`, if the exception was created without it.
      *
      * It is read-only, to not start the process by accident. To run the
      * process again, make a copy: `e.process.copy.execute`.
      **/
    const Process process;

    ///
    this(
            string msg,
            string file = __FILE__,
            size_t line = __LINE__,
            Throwable next = null) @nogc @safe pure nothrow {
        super(msg, file, line, next);
        this.process = Process.init;
    }

    /// ditto
    this(
            string msg,
            Throwable next,
            string file = __FILE__,
            size_t line = __LINE__) @nogc @safe pure nothrow {
        super(msg, file, line, next);
        this.process = Process.init;
    }

    /// ditto
    this(
            in string msg,
            const Process process,
            Throwable next = null,
            in string file = __FILE__,
            in size_t line = __LINE__) @safe pure nothrow {
        super(msg, file, line, next);
        this.process = process;
    }
}


/** Exception to be raised when process completed with unexpected exit code.
  *
  * See $(REF ProcessResult.ensureStatus, theprocess, process).
  **/
class ProcessStatusException : ProcessException
{
    /// Result of the process: exit code and output.
    ProcessResult result;

    ///
    this(
            in string msg,
            ProcessResult result,
            in string file = __FILE__,
            in size_t line = __LINE__) @safe {
        super(msg, result.process, null, file, line);
        this.result = result;
    }
}


/** Exception to be raised when process did not complete within the timeout
  * and was killed.
  *
  * The output collected so far is attached to the message, with the masked
  * values replaced by `***`.
  **/
version(Posix) class ProcessTimeoutException : ProcessException
{
    /// Output collected before the timeout. The masked values are not replaced.
    string output;

    ///
    this(
            in string msg,
            const Process process,
            in string output,
            in string file = __FILE__,
            in size_t line = __LINE__) @safe pure nothrow {
        super(msg, process, null, file, line);
        this.output = output;
    }

    /// The output with the masked values replaced by `***`.
    string maskedOutput() const @safe {
        return process.maskText(output);
    }
}
