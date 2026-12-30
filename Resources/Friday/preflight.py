"""Open sealed checkpoints in the parent only. This worker never dials a tunnel."""
import json
import math
import sys
import time

import rpc
import service
from audit import emit
from callback import Callback


def inspect(state, name, now=None):
    clock = time.time if now is None else lambda: now
    if not state or state.get('expires') is not None and state['expires'] <= clock():
        return False
    stub = rpc.Session('unused', Callback([], False), math.inf, service.Guard(),
                       lambda *args, **kwargs: None, clock)
    stub.event_name = name
    service.restore(stub, state, report=False)
    if not stub.subscription or stub.done or len(stub.subscription) != 3:
        return False
    rpc.key(stub.subscription[2])
    return True


def main():
    config = json.loads(service.receive())
    if set(config) - {'state', 'relay'}:
        return 3
    boss = inspect(config.get('state'), rpc.EVENT)
    approvals = inspect(config.get('relay'), service.approval.EVENT)
    emit(boss=boss, approvals=approvals, stage="checked")
    return 0 if boss and approvals else 4


if __name__ == '__main__':
    try:
        sys.exit(main())
    except Exception:
        sys.exit(5)

