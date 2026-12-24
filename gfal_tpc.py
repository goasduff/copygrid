#!/usr/bin/env python3
"""Third-party copy of one file with different credentials on each side.

    gfal_tpc.py push|pull SOURCE DESTINATION

gfal-copy uses the same bearer token for both sides. Here the source is read
with the VOMS proxy and the destination is written with the token $DST_TOKEN.
If $SRC_TOKEN is set, it is used for the source. Called by copyMan.sh.

Other variables: TIMEOUT (seconds), CHECK (adler32 or size), FORCE (overwrite).
"""
import os
import signal
import sys

import gfal2


def set_token(context, url, token):
    """Use a token for this URL only"""
    path = url.split("://", 1)[1]
    for scheme in ("davs", "https"):
        gfal2.cred_set(context, scheme + "://" + path, gfal2.cred_new("BEARER", token))


def main():
    mode, src, dst = sys.argv[1:]
    env = os.environ
    timeout = int(env.get("TIMEOUT", "7200"))

    # let Ctrl-C and the timeout stop a copy that is blocked inside gfal2
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    signal.alarm(timeout + 120)

    # otherwise gfal2 would use it for both sides
    env.pop("BEARER_TOKEN", None)
    context = gfal2.creat_context()

    proxy = env.get("X509_USER_PROXY") or "/tmp/x509up_u%d" % os.getuid()
    if os.path.exists(proxy):
        context.set_opt_string("X509", "CERT", proxy)
        context.set_opt_string("X509", "KEY", proxy)
    if env.get("SRC_TOKEN"):
        set_token(context, src, env["SRC_TOKEN"])
    if env.get("DST_TOKEN"):
        # for the parent directories too, which may have to be created
        set_token(context, env.get("DST_BASE") or dst, env["DST_TOKEN"])

    # third-party copy only, never through this machine
    http = "HTTP PLUGIN"
    context.set_opt_boolean(http, "ENABLE_REMOTE_COPY", True)
    context.set_opt_boolean(http, "ENABLE_STREAM_COPY", False)
    context.set_opt_boolean(http, "ENABLE_FALLBACK_TPC_COPY", False)
    context.set_opt_string(http, "DEFAULT_COPY_MODE", "3rd " + mode)
    if mode == "pull":
        # The destination reads the source and cannot use our proxy: ask the
        # source storage for a token that has the rights of the proxy.
        context.set_opt_boolean(http, "RETRIEVE_BEARER_TOKEN", True)

    params = context.transfer_parameters()
    params.timeout = timeout
    params.create_parent = True
    params.overwrite = bool(env.get("FORCE"))
    if env.get("CHECK") != "size":
        params.set_checksum(gfal2.checksum_mode.both, "ADLER32", "")

    try:
        context.filecopy(params, src, dst)
    except gfal2.GError as e:
        print("gfal2 error: %s (%s) - %s" % (e.code, os.strerror(e.code), e))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
