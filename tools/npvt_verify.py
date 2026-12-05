import sys,re,subprocess,tempfile, pathlib,os
sys.path.insert(0,"tools")
from npvt_decoder import decrypt
# These files are inside a private temporary directory and removed on exit.
temp_sources = tempfile.TemporaryDirectory(prefix="npvt-ref-sources-")
src=[]
methods=[]
for idx, (name, kind) in enumerate((("wh.a", "byte"), ("wh.b", "int"), ("wh.c", "int"))):
 output = pathlib.Path(temp_sources.name) / (name + ".java")
 subprocess.run(["jadx", "-q", "--single-class", name, "--single-class-output", str(output), "vendor/Npv.apk"], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
 source=output.read_text()
 arr=re.findall(r"new "+kind+r"\[\]\{([^}]*)\}", source)
 if len(arr) != 16: raise ValueError("unsupported table layout")
 for i,a in enumerate(arr): methods.append("static "+kind+"[] r"+str(idx)+"_"+str(i)+"(){return new "+kind+"[]{"+a+"};}")
 src.append("{"+",".join("r"+str(idx)+"_"+str(i)+"()" for i in range(len(arr)))+"}")
java="""import java.nio.file.*; public class Verify {
METHODS static byte[][] last=LAST; static int[][] mbl=MBL,ty=TY;
static int[] shift={0,5,10,15,4,9,14,3,8,13,2,7,12,1,6,11};
static void sh(byte[] a){byte[] b=a.clone();for(int i=0;i<16;i++)a[i]=b[shift[i]];}
static byte[] run(byte[] data){byte[] ctr=java.util.Arrays.copyOf(data,16), out=new byte[data.length-16];byte[] s=null;
for(int p=0;p<out.length;p++){if((p&15)==0){s=ctr.clone();sh(s);for(int col=0;col<4;col++){int n=col*4;for(int[][] t:new int[][][]{ty,mbl}){int a=t[n][s[n]&255],b=t[n+1][s[n+1]&255],c=t[n+2][s[n+2]&255],d=t[n+3][s[n+3]&255];for(int i=0;i<4;i++){int hi=28-i*8,lo=24-i*8;int x=((a>>>hi)&15)^((b>>>hi)&15),y=((c>>>hi)&15)^((d>>>hi)&15);int z=((a>>>lo)&15)^((b>>>lo)&15),w=((c>>>lo)&15)^((d>>>lo)&15);s[n+i]=(byte)(((x^y)<<4)|(z^w));}}}sh(s);for(int i=0;i<16;i++)s[i]=last[i][s[i]&255];for(int i=15;i>=0;i--)if(++ctr[i]!=0)break;}out[p]=(byte)(data[p+16]^s[p&15]);}return out;}
public static void main(String[] args)throws Exception{Files.write(Path.of(args[1]),run(Files.readAllBytes(Path.of(args[0]))));}}""".replace("METHODS"," ".join(methods)).replace("LAST",src[0]).replace("MBL",src[1]).replace("TY",src[2])
with tempfile.TemporaryDirectory(prefix="npvt-ref-") as d:
 p=pathlib.Path(d);(p/"Verify.java").write_text(java)
 subprocess.run(["javac",str(p/"Verify.java")],check=True,capture_output=True)
 vectors=[os.urandom(size+16) for size in (0,1,15,16,17,64,257)]
 vectors.append(bytes([255])*16+os.urandom(48))
 for data in vectors:
  (p/"in").write_bytes(data)
  subprocess.run(["java","-cp",d,"Verify",str(p/"in"),str(p/"out")],check=True,capture_output=True)
  assert decrypt(data,"vendor/Npv.apk")== (p/"out").read_bytes()
print("JVM reference comparison passed for synthetic inputs and counter rollover")
