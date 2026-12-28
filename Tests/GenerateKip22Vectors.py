# Independent public test vectors using only Python standard-library arithmetic.
import hashlib,hmac,json
from pathlib import Path
p=2**256-2**32-977;n=0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141
g=(0x79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798,0x483ada7726a3c4655da4fbfc0e1108a8fd17b448a68554199c47d08ffb10d4b8)
def add(a,b):
 if a is None:return b
 if b is None:return a
 x,y=a;u,v=b
 if x==u and (y+v)%p==0:return None
 m=((3*x*x)*pow(2*y,-1,p) if a==b else (v-y)*pow(u-x,-1,p))%p
 z=(m*m-x-u)%p;return z,(m*(x-z)-y)%p
def pub(k):
 a=None;b=g
 while k:
  if k&1:a=add(a,b)
  b=add(b,b);k>>=1
 return bytes([2+(a[1]&1)])+a[0].to_bytes(32,'big')
def child(node,i):
 k,c=node;data=(b'\0'+k.to_bytes(32,'big')) if i&2**31 else pub(k)
 z=hmac.new(c,data+i.to_bytes(4,'big'),hashlib.sha512).digest();t=int.from_bytes(z[:32],'big');assert t<n
 return (k+t)%n,z[32:]
words='abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about'
seed=hashlib.pbkdf2_hmac('sha512',words.encode(),b'mnemonic',2048)
z=hmac.new(b'Bitcoin seed',seed,hashlib.sha512).digest();node=(int.from_bytes(z[:32],'big'),z[32:])
for i in [22,111111]:node=child(node,i+2**31)
fp=hashlib.new('ripemd160',hashlib.sha256(pub(node[0])).digest()).digest()[:4];account=child(node,2**31)
raw=bytes.fromhex('0390a241')+b'\3'+fp+(2**31).to_bytes(4,'big')+account[1]+pub(account[0]);raw+=hashlib.sha256(hashlib.sha256(raw).digest()).digest()[:4]
alphabet='123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz'
def base58(data):
 value=int.from_bytes(data,'big');out=''
 while value:value,r=divmod(value,58);out=alphabet[r]+out
 return out
ktub=base58(raw)
main=bytes.fromhex('038f332e')+raw[4:78]
kpub=base58(main+hashlib.sha256(hashlib.sha256(main).digest()).digest()[:4])
chars='qpzry9x8gf2tvdw0s3jn54khce6mua7l';generators=[0x98f2bc8e61,0x79b76d99e2,0xf33e5fb3c4,0xae2eabe2a8,0x1e4f43e470]
def addr(key,prefix):
 script=b'\x20'+key[1:]+b'\xac';raw=b'\x08'+hashlib.blake2b(script,digest_size=32).digest();bits=''.join(f'{b:08b}' for b in raw);bits+='0'*((-len(bits))%5);data=[int(bits[i:i+5],2) for i in range(0,len(bits),5)];c=1
 for v in [ord(x)&31 for x in prefix]+[0]+data+[0]*8:
  top=c>>35;c=((c&((1<<35)-1))<<5)^v
  for i,j in enumerate(generators):
   if top>>i&1:c^=j
 c^=1;return prefix+':'+''.join(chars[x] for x in data+[(c>>(5*i))&31 for i in range(7,-1,-1)])
vectors=[]
for chain in [0,1]:
 for i in [0,1,19]:
  key=pub(child(child(account,chain),i)[0]);vectors.append({'chain':chain,'index':i,'publicKey':key.hex(),'testnet':addr(key,'kaspatest'),'mainnet':addr(key,'kaspa')})
output={'note':'Independent Python standard-library BIP32/secp256k1/CashAddr arithmetic; public BIP39 test vector only.','mnemonic':words,'ktub':ktub,'kpub':kpub,'vectors':vectors}
target=Path(__file__).resolve().parent/'Fixtures/Kip22Account.json'
encoded=json.dumps(output,indent=2)+'\n'
import sys
if '--check' in sys.argv:
 assert target.read_text()==encoded,'Independent KIP-22 fixture changed'
 print('PASS: independent KIP-22 public vectors reproduce exactly')
else:
 target.write_text(encoded)
 print('Generated six independent public KIP-22 vectors')
