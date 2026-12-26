/** Module that defines exceptions that may be thrown when dealing with
  * processes spawned by this library.
  **/
module theprocess.exception;

private import std.exception;


/// Exception to be raise by Process struct
class ProcessException : Exception
{
    mixin basicExceptionCtors;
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
            in string output,
            in string file = __FILE__,
            in size_t line = __LINE__) @safe pure nothrow {
        super(msg, file, line);
        this.output = output;
    }
}
