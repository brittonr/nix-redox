# The guest's source set, shared by the native rebuild and Snix recipes. One
# import per evaluation, so each pinned tree and lock file is read once.
# REDOX_SOURCE_MIRROR (set by the test scripts when the runner serves a
# --source-mirror) fetches everything from that mirror instead of upstream.
import ./. {
  system = "x86_64-unknown-redox";
  tools = import ../stage0-tools.nix;
  pins = builtins.fromJSON (builtins.readFile ./pins.json);
  mirror =
    let value = builtins.getEnv "REDOX_SOURCE_MIRROR"; in
    if value == "" then null else value;
}
