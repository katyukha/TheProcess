/** Module that provides components to easily run other programs.
  **/
module theprocess;

public import theprocess.process: Process, ProcessResult;
public import theprocess.utils: resolveProgram, isProcessRunning;
public import theprocess.exception: ProcessException, ProcessStatusException;
version(Posix) public import theprocess.exception: ProcessTimeoutException;
version(Posix) public import theprocess.wait_strategy: isWaitStrategy, PollWaitStrategy;
version(Posix) public import theprocess.utils: SystemUser, getSystemUser, getCurrentUser, isCurrentUser, systemUserExists;
version(linux) public import theprocess.process_info: ProcessInfo, getProcessInfo;
version(OSX) public import theprocess.process_info: ProcessInfo, getProcessInfo;
