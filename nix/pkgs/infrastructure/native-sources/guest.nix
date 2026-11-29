# The guest's source set, shared by the native rebuild and Snix recipes. One
# import per evaluation, so each pinned tree and lock file is read once.
import ./. {
  system = "x86_64-unknown-redox";
  tools = import ../stage0-tools.nix;
  pins = builtins.fromJSON (builtins.readFile ./pins.json);
}
