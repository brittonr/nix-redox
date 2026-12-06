"""Write CPython's build for Redox as steps for the guest recipe.

Reads `make -n Programs/_freeze_module python` from a tree configured for
x86_64-unknown-redox (the flake check cpython-source-agreement does this) and
prints one step per line for cpython in native-userspace-build.nix:

  cflags FLAGS...                 $(PY_STDMODULE_CFLAGS), as "${cflags[@]}"
  compile OBJECT SOURCE FLAGS...  $(CC) FLAGS -c SOURCE -o OBJECT
  archive LIBRARY OBJECTS...      llvm-ar rcs LIBRARY OBJECTS
  link PROGRAM ARGUMENTS...       link PROGRAM from ARGUMENTS (objects, libraries)
  freeze NAME SOURCE HEADER       Programs/_freeze_module NAME SOURCE HEADER

Arguments are shell words for bash's `eval "args=(...)"`. Any other command
in the make output is an error, so a changed Makefile fails the check.

usage: generate.py CC CFLAGS < make-n.out > steps
"""

import re
import shlex
import sys


def main():
    cc, cflags = sys.argv[1], shlex.split(sys.argv[2])
    text = sys.stdin.read().replace("\\\n", " ")
    # The build-information defines run git; a release tree has no history.
    text = re.sub(r"`[^`]*`", "", text)
    out = ["cflags " + shlex.join(cflags)]
    for line in text.splitlines():
        words = shlex.split(line)
        if not words or words[:2] == ["rm", "-f"]:
            continue
        # Paths stay as make writes them (./Python/...): __FILE__ is compiled in.
        command, args = words[0], words[1:]
        if command == cc and "-c" in args:
            obj = args[args.index("-o") + 1]
            del args[args.index("-o") : args.index("-o") + 2]
            args.remove("-c")
            sources = [arg for arg in args if arg.endswith(".c") and not arg.startswith("-")]
            if len(sources) != 1:
                sys.exit(f"one source expected: {line}")
            args.remove(sources[0])
            out.append(f"compile {shlex.join([obj, sources[0]])} {abbreviate(args, cflags)}")
        elif command == cc:
            program = args[args.index("-o") + 1]
            del args[args.index("-o") : args.index("-o") + 2]
            out.append(f"link {shlex.join([program] + args)}")
        elif command.endswith("llvm-ar") and args[0] == "rcs":
            out.append("archive " + shlex.join(args[1:]))
        elif len(args) == 4 and args[0] == "./Programs/_freeze_module.py":
            out.append("freeze " + shlex.join(args[1:]))
        else:
            sys.exit(f"unexpected build command: {line}")
    print("\n".join(out))


def abbreviate(args, cflags):
    """Shell words for ARGS, with the shared CFLAGS as "${cflags[@]}"."""
    n = len(cflags)
    for i in range(len(args) - n + 1):
        if args[i : i + n] == cflags:
            return " ".join(
                filter(None, [shlex.join(args[:i]), '"${cflags[@]}"', shlex.join(args[i + n :])])
            )
    return shlex.join(args)


main()
