"""Opt-in outbound HTTPS: exact host allowlist, DNS pinning, no redirects/proxies."""
import http.client
import ipaddress
import json
import re
import socket
import ssl
from urllib.parse import urlsplit

class TransportError(Exception): pass

class PinnedHTTPS(http.client.HTTPSConnection):
    def __init__(self,host,address,timeout):
        super().__init__(host,443,timeout=timeout,context=ssl.create_default_context())
        self.address=address
    def connect(self):
        family,sockaddr=self.address
        raw=socket.socket(family,socket.SOCK_STREAM);raw.settimeout(self.timeout)
        try:
            raw.connect(sockaddr)
            self.sock=self._context.wrap_socket(raw,server_hostname=self.host)
        except Exception:raw.close();raise

class HTTPS:
    def __init__(self,hosts,network_enabled=False,resolver=socket.getaddrinfo,connection_factory=PinnedHTTPS):
        self.hosts=frozenset(hosts);self.enabled=network_enabled;self.resolver=resolver;self.factory=connection_factory
    def validate(self,url):
        if not isinstance(url,str) or len(url)>4096 or any(ord(c)<=32 or ord(c)>126 for c in url) or '\\' in url:raise TransportError('invalid_url')
        try:p=urlsplit(url);port=p.port
        except ValueError:raise TransportError('invalid_url') from None
        if p.scheme!='https' or p.username or p.password or p.fragment or port not in (None,443) or p.hostname not in self.hosts:raise TransportError('destination_not_allowed')
        if not re.fullmatch(r'[a-zA-Z0-9.-]+',p.hostname or '') or p.hostname.endswith('.'):raise TransportError('invalid_host')
        return p
    def addresses(self,host):
        try:answers=self.resolver(host,443,type=socket.SOCK_STREAM)
        except Exception:raise TransportError('dns_failed') from None
        addresses=[]
        for family,kind,proto,canon,sockaddr in answers:
            try:ip=ipaddress.ip_address(sockaddr[0])
            except ValueError:raise TransportError('invalid_dns') from None
            if (family not in (socket.AF_INET,socket.AF_INET6) or not ip.is_global or ip.is_multicast or ip.is_reserved or ip.is_loopback or ip.is_link_local or ip.is_unspecified or getattr(ip,'ipv4_mapped',None) or getattr(ip,'sixtofour',None) or getattr(ip,'teredo',None)):raise TransportError('non_public_destination')
            addresses.append((family,sockaddr))
        if not addresses:raise TransportError('dns_empty')
        return addresses
    def post(self,url,body,headers):
        p=self.validate(url)
        if not self.enabled:raise TransportError('network_disabled')
        if not isinstance(body,bytes) or len(body)>262144:raise TransportError('body_limit')
        for k,v in headers.items():
            if not isinstance(k,str) or not isinstance(v,str) or '\r' in k+v or '\n' in k+v:raise TransportError('invalid_header')
            if k.lower() in ('host','content-length','transfer-encoding','connection','cookie'):raise TransportError('reserved_header')
        conn=self.factory(p.hostname,self.addresses(p.hostname)[0],10)
        try:
            conn.request('POST',(p.path or '/')+('?' + p.query if p.query else ''),body=body,headers=headers)
            response=conn.getresponse();status=response.status
            if 300<=status<400:raise TransportError('redirect_blocked')
            if not 200<=status<300:return status,{}
            raw=response.read(262145)
            if len(raw)>262144:raise TransportError('response_limit')
            result=json.loads(raw) if raw else {}
            if not isinstance(result,dict):raise TransportError('invalid_response')
            return status,result
        except TransportError:raise
        except Exception:raise TransportError('https_request_failed') from None
        finally:conn.close()
