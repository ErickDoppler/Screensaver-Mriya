param([string]$list)
Add-Type -AssemblyName System.Drawing
Add-Type -ReferencedAssemblies System.Drawing @"
using System;using System.IO;using System.Text;using System.Drawing;using System.Drawing.Imaging;using System.Runtime.InteropServices;
public class Four{
 static double[] E={1,3,6,10,15,20,30,40,60,90,130,500};
 public static long[,,] cnt=new long[2,12,5]; // layer, bin, {blocks, >2, >4, >8, sum*100}
 public static void Add(string png,string raw){
  var B=new Bitmap(png);int w=B.Width,h=B.Height;var L=B.LockBits(new Rectangle(0,0,w,h),ImageLockMode.ReadOnly,PixelFormat.Format32bppArgb);var x=new byte[w*h*4];Marshal.Copy(L.Scan0,x,0,x.Length);B.UnlockBits(L);
  var by=File.ReadAllBytes(raw);int rw=BitConverter.ToInt32(by,0),rh=BitConverter.ToInt32(by,4),cw=BitConverter.ToInt32(by,8);if(rw!=w||cw!=w)throw new Exception("size "+rw+" "+cw+" "+w);
  int n=w*h;Func<int,int,float> f=(k,i)=>BitConverter.ToSingle(by,16+4*(k*n+i));
  for(int by_=0;by_+1<h;by_+=2)for(int bx=0;bx+1<w;bx+=2){
   double dmin=1e9,dmax=0;int lay=-1;bool mix=false;
   for(int q=0;q<4;q++){int X=bx+(q&1),Y=h-1-(by_+(q>>1));int i=Y*w+X;double ds=f(0,i),dc=f(1,i),T=f(2,i);int l;double d;
    if(ds<400){mix=true;break;} // the aircraft
    if(T<0.5&&dc<ds){l=1;d=dc;}else if(ds<5e5&&T>0.9){l=0;d=ds;}else{mix=true;break;}
    if(lay<0)lay=l;else if(lay!=l){mix=true;break;} if(d<dmin)dmin=d;if(d>dmax)dmax=d;}
   if(mix)continue;
   double worst=0;for(int c=0;c<3;c++){double a=0;for(int q=0;q<4;q++)a+=x[((by_+(q>>1))*w+bx+(q&1))*4+c];a/=4;for(int q=0;q<4;q++)worst=Math.Max(worst,Math.Abs(x[((by_+(q>>1))*w+bx+(q&1))*4+c]-a));}
   double km=dmin/1000;int b=0;while(b<11&&km>=E[b])b++;
   cnt[lay,b,0]++;if(worst>2)cnt[lay,b,1]++;if(worst>4)cnt[lay,b,2]++;if(worst>8)cnt[lay,b,3]++;cnt[lay,b,4]+=(long)(worst*100);}
 }
 public static string Table(){var s=new StringBuilder();for(int l=0;l<2;l++){s.AppendLine((l==0?"GROUND":"CLOUDS")+"   km        blocks   avg diff   >2/255   >4/255   >8/255");for(int b=0;b<12;b++){long n=cnt[l,b,0];if(n<300)continue;s.AppendLine(string.Format("       {0,4}-{1,-4} {2,9}   {3,6:F2}   {4,6:F1}%  {5,6:F1}%  {6,6:F1}%",b==0?0:E[b-1],E[b],n,cnt[l,b,4]/100.0/n,100.0*cnt[l,b,1]/n,100.0*cnt[l,b,2]/n,100.0*cnt[l,b,3]/n));}}cnt=new long[2,12,5];return s.ToString();}
}
"@
foreach($n in $list.Split(',')){ [Four]::Add((Resolve-Path "f_$n.png"),(Resolve-Path "f_$n.raw")); if($n -eq 'haze' -or $n -eq 'himalaya'){ $n; [Four]::Table() } }
'ALL OTHERS TOGETHER'; [Four]::Table()
