import sys,os,json,signal,subprocess
from http.server import BaseHTTPRequestHandler
def child_environment(bearer,root):
    return {'PATH':'/usr/bin:/bin:/usr/sbin:/sbin','LANG':'en_US.UTF-8',
      'FRIDAY_LOCAL_AUTH':'Bearer '+bearer,
      'XDG_CONFIG_HOME':str(root),'TUNNEL_CLIENT_PROFILE_DIR':str(root/'profiles')}

def handler_for(session):
    class Handler(BaseHTTPRequestHandler):
        def setup(self):
            self.request.settimeout(3)
            super().setup()
        def log_message(self,*args):pass
        def do_GET(self):
            # Only /mcp exists. Missing OAuth metadata must be 404, not a fake document.
            if self.path!='/mcp':return self.respond(404,{'error':'not_found'})
            self.respond(405,{'error':'method_not_allowed'})
        def do_POST(self):
            self.connection.settimeout(2)
            if self.path!='/mcp':return self.respond(404,{'error':'not_found'})
            if self.headers.get('Origin') or self.headers.get('Transfer-Encoding'):return self.respond(403,{'error':'unsupported_request'})
            if self.headers.get('Content-Type','').split(';')[0]!='application/json':return self.respond(415,{'error':'unsupported_media_type'})
            try:
                count=int(self.headers.get('Content-Length','0'))
                if not 0<count<=16384:return self.respond(413,{'error':'request_too_large'})
                raw=self.rfile.read(count)
                if len(raw)!=count:return self.respond(400,{'error':'incomplete_body'})
                code,result=session.handle(self.headers.get('Authorization'),raw);self.respond(code,result)
            except (ValueError,TimeoutError,OSError):self.close_connection=True
        def respond(self,code,result):
            data=json.dumps(result,ensure_ascii=False).encode() if result is not None else b''
            self.send_response(code);self.send_header('Content-Type','application/json')
            self.send_header('Cache-Control','no-store');self.send_header('Content-Length',str(len(data)))
            self.end_headers();self.wfile.write(data)
    return Handler

def stop_process(process):
    if process is None:return True
    try:os.killpg(process.pid,signal.SIGTERM)
    except ProcessLookupError:pass
    try:process.wait(timeout=2)
    except subprocess.TimeoutExpired:
        try:os.killpg(process.pid,signal.SIGKILL)
        except ProcessLookupError:pass
        process.wait(timeout=2)
    return process.poll() is not None

def common_flags(args,root,port):
    return ['--config',str(root/'empty.yaml'),'--profile-dir',str(root/'profiles'),
      '--control-plane.api-key','file:/dev/stdin','--control-plane.base-url','https://api.openai.com',
      '--control-plane.organization-id',args.organization_id,'--control-plane.tunnel-id',args.tunnel_id,
      '--mcp.server-url','http://127.0.0.1:%d/mcp'%port,
      '--mcp.extra-headers','Authorization: env:FRIDAY_LOCAL_AUTH',
      '--mcp.discovery-extra-headers','Authorization: env:FRIDAY_LOCAL_AUTH','--health.listen-addr','127.0.0.1:0']

