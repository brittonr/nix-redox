# Shared pin for the host cross compiler and the offline guest source archive.
{
  url = "https://gitlab.redox-os.org/redox-os/llvm-project.git";
  rev = "9c9daa44c511740a37eff408c46c2553885625ca";
  ref = "redox-2025-10-03";
  sparseNarHash = "sha256-LtdjcUWLJCEcuBOCy+a/ybtZzBPRdqNeJ2NyXfcxNo4=";
  sparseCheckout = [
    "llvm"
    "clang"
    "lld"
    "cmake"
    "third-party"
    "libcxx"
    "libcxxabi"
    "libunwind"
    "libc"
    "runtimes"
  ];
}
