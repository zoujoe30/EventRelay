import json,re,transport
from urllib.parse import urlsplit
from audit import log
class Callback(transport.HTTPS):
    def __init__(self,hosts,network_enabled=False):
        from public import verified
        super().__init__(hosts,network_enabled,resolver=verified)
    def validate(self,url):
        host=urlsplit(url).hostname or ''
        if not re.fullmatch(r'(?:[a-z0-9-]+\.)*(?:openai\.com|chatgpt\.com)',host):
            log('unrecognized_callback_domain');raise transport.TransportError('host')
        if self.hosts and host not in self.hosts:raise transport.TransportError('host_change')
        self.hosts=frozenset([host])
        return super().validate(url)
    def post(self,url,body,headers):
        phase='verify' if json.loads(body).get('type')=='verification' else 'event'
        log(phase+'_attempt')
        try:
            code,data=super().post(url,body,headers)
            log(phase+'_http',code=code)
            return code,data
        except transport.TransportError as e:
            allowed={'invalid_url','invalid_host','invalid_dns','non_public_destination','dns_empty','https_request_failed','destination_not_allowed','redirect_blocked','invalid_response','invalid_header','host'}
            log(phase+'_failed',reason=str(e) if str(e) in allowed else 'other');raise
