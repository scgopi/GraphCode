"""Refuses to start anything that could open the real workspace: on macOS graphcoded ignores
HOME and opens ~/.graphcode unless GRAPHCODE_SUPPORT_DIR says otherwise."""

import os
import pwd
import sys


def require(env):
    real_home = os.path.realpath(pwd.getpwuid(os.getuid()).pw_dir)
    for key in ("GRAPHCODE_SUPPORT_DIR", "ZMX_DIR"):
        value = (env.get(key) or "").strip()
        path = os.path.realpath(value) if value else ""
        if not path or path == real_home or path.startswith(real_home + os.sep):
            sys.exit(f"refusing to run: {key} is {value or 'empty'}, not a throwaway folder")
    return env
