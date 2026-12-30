import json
def emit(**fields):
    print(json.dumps(fields,separators=(',',':')),flush=True)
def log(stage,**fields):
    if stage in ('web_subscribe','web_unsubscribe','web_delivered','web_receipt','events/subscribe','events/unsubscribe','delivered','delivery_failed','expired','tools/call','verify_failed','rpc_rejected','event_failed','verify_attempt','event_attempt','events/list'):
        emit(stage=stage)
