import struct
def box(t,*p): b=b''.join(p); return struct.pack('>I',8+len(b))+t+b
def full(t,vf,*p): return box(t,struct.pack('>I',vf),*p)
u32=lambda *a: struct.pack('>%dI'%len(a),*a)
FR=bytes([0x21,0x10,0x04,0x60,0x8c,0x1c]); SR=44100
N=2584; per=430; dur=N*1024
mat=u32(0x10000,0,0,0,0x10000,0,0,0,0x40000000)
def desc(tag,b): return bytes([tag,len(b)])+b
es=desc(3,b'\0\1\0'+desc(4,b'\x40\x15\0\0\0'+u32(128000,128000)+desc(5,b'\x12\x10'))+desc(6,b'\x02'))
mp4a=box(b'mp4a',b'\0'*6+b'\0\1'+b'\0'*8+struct.pack('>HHHH',2,16,0,0)+u32(SR<<16),full(b'esds',0,es))
stbl=box(b'stbl',full(b'stsd',0,u32(1),mp4a),full(b'stts',0,u32(0)),full(b'stsc',0,u32(0)),full(b'stsz',0,u32(0,0)),full(b'stco',0,u32(0)))
minf=box(b'minf',full(b'smhd',0,u32(0)),box(b'dinf',full(b'dref',0,u32(1),full(b'url ',1))),stbl)
mdia=box(b'mdia',full(b'mdhd',0,u32(0,0,SR,dur),b'\x55\xc4\0\0'),full(b'hdlr',0,u32(0),b'soun',b'\0'*12,b'S\0'),minf)
trak=box(b'trak',full(b'tkhd',7,u32(0,0,1,0,dur,0,0),struct.pack('>HHHH',0,0,0x100,0),mat,u32(0,0)),mdia)
moov=box(b'moov',full(b'mvhd',0,u32(0,0,SR,dur,0x10000),b'\1\0'+b'\0'*10,mat,b'\0'*24,u32(2)),box(b'mvex',full(b'trex',0,u32(1,1,1024,len(FR),0))),trak)
out=box(b'ftyp',b'dash',u32(0),b'iso6mp41')+moov
i=0;seq=1
while i<N:
    n=min(per,N-i)
    def moof(off): return box(b'moof',full(b'mfhd',0,u32(seq)),box(b'traf',full(b'tfhd',0x20000,u32(1)),full(b'tfdt',0,u32(i*1024)),full(b'trun',1,u32(n,off))))
    m=moof(len(moof(0))+8); out+=m+box(b'mdat',FR*n); i+=n;seq+=1
open('s.m4a','wb').write(out)
