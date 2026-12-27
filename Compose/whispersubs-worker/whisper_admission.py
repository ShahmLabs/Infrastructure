"""Authenticated host-owned durable boundary transport for WhisperSubs.
No shared SQLite filesystem across Windows and Linux. Bind externally only after firewall review.
"""
import hashlib,hmac,json,secrets,threading,time,http.client,re
from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
from pathlib import Path

def sign(key,obj):
    return hmac.new(key,json.dumps(obj,sort_keys=True,separators=(',',':')).encode(),hashlib.sha256).hexdigest()
def keyfile(path):
    key=Path(path).read_bytes()
    if len(key)!=32: raise ValueError('Expected 32-byte key')
    return key
class Server(ThreadingHTTPServer):
    daemon_threads=True
    def __init__(self,boundary,key,address=('127.0.0.1',0)):
        if len(key)!=32: raise ValueError('Invalid key')
        self.boundary,self.key=boundary,key
        self.epoch=secrets.token_hex(32); self.lock=threading.Lock(); self.used={}
        super().__init__(address,Handler)
    def execute(self,m,sig):
        if not isinstance(m,dict) or set(m)!={'epoch','nonce','timestamp','action','token'} or not hmac.compare_digest(sign(self.key,m),sig): raise PermissionError('Bad request signature')
        now=time.time()
        if m['epoch']!=self.epoch or type(m['timestamp']) is not int or abs(now-m['timestamp'])>30 or not re.fullmatch('[0-9a-f]{64}',m['nonce']): raise PermissionError('Expired or invalid request')
        with self.lock:
            self.used={n:t for n,t in self.used.items() if t>=now-31}
            if m['nonce'] in self.used or len(self.used)>=8192: raise PermissionError('Replay or capacity limit')
            self.used[m['nonce']]=m['timestamp']
            if m['action']=='enter' and m['token'] is None:
                try: return {'admitted':True,'token':self.boundary.enter('whispersubs')}
                except PermissionError: return {'admitted':False}
            if m['action']=='leave' and isinstance(m['token'],str) and re.fullmatch('[0-9a-f]{32}',m['token']):
                self.boundary.leave(m['token'],'whispersubs'); return {'released':True}
            raise PermissionError('Invalid action')
class Handler(BaseHTTPRequestHandler):
    def setup(self): super().setup(); self.connection.settimeout(3)
    def log_message(self,*a): pass
    def reply(self,status,obj):
        data=json.dumps(obj).encode(); self.send_response(status); self.send_header('Content-Length',str(len(data))); self.send_header('Content-Type','application/json'); self.end_headers(); self.wfile.write(data)
    def do_GET(self):
        if self.path!='/challenge': return self.reply(404,{})
        self.reply(200,{'epoch':self.server.epoch})
    def do_POST(self):
        try:
            if self.path!='/ticket' or self.headers.get('Transfer-Encoding') or len(self.headers.get_all('Content-Length',[]))!=1: raise ValueError()
            n=int(self.headers['Content-Length']);
            if not 0<n<=2048: raise ValueError()
            obj=json.loads(self.rfile.read(n)); m=obj['message']; result=self.server.execute(m,obj['signature'])
            self.reply(200,{'result':result,'signature':sign(self.server.key,{'domain':'whisper-response-v1','message':m,'result':result})})
        except (ValueError,TypeError,KeyError,PermissionError,RuntimeError,OSError): self.reply(403,{'error':'denied'})
class Client:
    def __init__(self,host,port,key):
        if len(key)!=32: raise ValueError('Invalid key')
        self.host,self.port,self.key=host,port,key
    def request(self,method,path,body=None):
        c=http.client.HTTPConnection(self.host,self.port,timeout=5)
        try:
            c.request(method,path,body=body,headers={'Content-Type':'application/json'}); r=c.getresponse(); raw=r.read(4097)
            if r.status!=200 or len(raw)>4096: raise RuntimeError('Admission unavailable')
            return json.loads(raw)
        finally: c.close()
    def command(self,action,token=None):
        m={'epoch':self.request('GET','/challenge')['epoch'],'nonce':secrets.token_hex(32),'timestamp':int(time.time()),'action':action,'token':token}
        obj=self.request('POST','/ticket',json.dumps({'message':m,'signature':sign(self.key,m)})); result=obj['result']
        if not hmac.compare_digest(sign(self.key,{'domain':'whisper-response-v1','message':m,'result':result}),obj['signature']): raise PermissionError('Bad response signature')
        if action=='enter' and (result=={'admitted':False} or (set(result)=={'admitted','token'} and result['admitted'] is True and re.fullmatch('[0-9a-f]{32}',result['token']))): return result
        if action=='leave' and result=={'released':True}: return result
        raise RuntimeError('Invalid response')
