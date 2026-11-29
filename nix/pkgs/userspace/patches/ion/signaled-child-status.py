#!/usr/bin/env python3
"""Give commands killed by a signal an exit status instead of aborting Ion.

Pinned Ion maps every WaitStatus::Signaled child except SIGPIPE to
PipelineError::Interrupted. That error ends the script, and main.rs then
re-raises the child's signal on the shell itself. So `prog; echo $?` never
reaches the echo when prog faults: the parent saw the death through waitpid
(kernel and relibc report WIFSIGNALED/SIGSEGV correctly) but threw the script
away. Background jobs had the opposite gap: watch_background ignored
Signaled and reported exit 0.

Keep the interrupt semantics for the job-control signals Ion already treats
as interrupts (SIGINT, SIGTERM, SIGHUP). Any other terminating signal, e.g.
SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT or SIGKILL, is a failed command:
print a diagnostic and use status 128 + signo, as POSIX shells do.

The exact anchors are intentional fail-closed checks: a source update needs a
fresh review of this wait logic.
"""

from pathlib import Path
import sys


root = Path(sys.argv[1]) if len(sys.argv) == 2 else None
if root is None:
    raise SystemExit("usage: signaled-child-status.py ION_SOURCE_ROOT")

path = root / "src/lib/shell/pipe_exec/job_control.rs"
text = path.read_text()

replacements = [
    (
        # Share the pipefail bookkeeping between normal exits and signal deaths.
        '''impl From<PipeErrorPropagation> for Status {''',
        '''impl PipeErrorPropagation {
    fn record(&mut self, status: Status) {
        match self {
            Self::LastCommand(_) => *self = Self::LastCommand(status),
            Self::NoErrorYet(_) => {
                *self = if status.is_failure() {
                    Self::FirstErrorFound(status)
                } else {
                    Self::NoErrorYet(status)
                };
            }
            Self::FirstErrorFound(_) => {}
        }
    }
}

impl From<PipeErrorPropagation> for Status {''',
    ),
    (
        '''                Ok(WaitStatus::Exited(_, status)) => exit_status = status,
                Ok(WaitStatus::Stopped(..)) => {''',
        '''                Ok(WaitStatus::Exited(_, status)) => exit_status = status,
                Ok(WaitStatus::Signaled(_, signal, _)) => {
                    exit_status = Status::from_signal(signal as u8).as_os_code()
                }
                Ok(WaitStatus::Stopped(..)) => {''',
    ),
    (
        '''                Ok(WaitStatus::Exited(_, status)) => {
                    let status = Status::from_exit_code(status);
                    match exit_status {
                        PipeErrorPropagation::LastCommand(_) => {
                            exit_status = PipeErrorPropagation::LastCommand(status.into())
                        }
                        PipeErrorPropagation::NoErrorYet(_) => {
                            exit_status = if status.is_failure() {
                                PipeErrorPropagation::FirstErrorFound(status)
                            } else {
                                PipeErrorPropagation::NoErrorYet(status)
                            };
                        }
                        PipeErrorPropagation::FirstErrorFound(_) => {}
                    }
                }
                Ok(WaitStatus::Signaled(pid, signal, core_dumped)) => {
                    if signal == signal::Signal::SIGPIPE {
                    } else if core_dumped {
                        signaled = Some(PipelineError::CoreDump(pid));
                    } else {
                        if signal == Signal::SIGINT {
                            let _ = signal::kill(pid, signal);
                        } else {
                            let _ = self.handle_signal(signal);
                        }
                        signaled = Some(PipelineError::Interrupted(pid, signal));
                    }
                }''',
        '''                Ok(WaitStatus::Exited(_, status)) => {
                    exit_status.record(Status::from_exit_code(status))
                }
                Ok(WaitStatus::Signaled(pid, signal, core_dumped)) => {
                    if signal == signal::Signal::SIGPIPE {
                    } else if matches!(signal, Signal::SIGINT | Signal::SIGTERM | Signal::SIGHUP) {
                        if signal == Signal::SIGINT {
                            let _ = signal::kill(pid, signal);
                        } else {
                            let _ = self.handle_signal(signal);
                        }
                        signaled = Some(PipelineError::Interrupted(pid, signal));
                    } else {
                        // The command died (fault, abort, SIGKILL); the shell
                        // was not interrupted. Report it and keep running.
                        eprintln!(
                            "ion: process ({}) ended by signal {}{}",
                            pid,
                            signal,
                            if core_dumped { " (core dumped)" } else { "" }
                        );
                        exit_status.record(Status::from_signal(signal as u8));
                    }
                }''',
    ),
]

for old, new in replacements:
    if text.count(old) != 1:
        raise SystemExit("ion signaled child status: unexpected job_control.rs wait logic")
    text = text.replace(old, new, 1)
path.write_text(text)
