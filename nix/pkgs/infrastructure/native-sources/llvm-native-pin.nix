# The Redox fork used by nix/pkgs/userspace/llvm-redox.nix. Unlike the host
# fetchgit's sparse NAR, the guest fetchGit checkout is pinned by Git revision.
{
  url = "https://gitlab.redox-os.org/redox-os/llvm-project.git";
  rev = "9c9daa44c511740a37eff408c46c2553885625ca";
}
