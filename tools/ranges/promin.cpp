#include <numeric>
#include <algorithm>
#include <cstdio>
#include <vector>
#include <cmath>
// Flood in descending height. The first time the island of a summit
// touches higher land gives the highest pass leading to a higher summit.
int main(int ac, char **av){
 for(int arg=1;arg<ac;++arg){
  FILE *f=fopen(av[arg],"rb");
  if(!f || fseek(f,0,SEEK_END)) return 1;
  long bytes=ftell(f);
  if(bytes<=0 || bytes%4) return 1;
  int m=bytes/4,n=sqrt(m);
  if(n*n!=m) return 1;
  rewind(f);
  std::vector<float> z(m);
  if(fread(z.data(),4,m,f)!=m) return 1;
  fclose(f);
  std::vector<int> idx(m),p(m,-1),saddle(m,-1);
  std::iota(idx.begin(),idx.end(),0);
  std::sort(idx.begin(),idx.end(),[&](int a,int b){return z[a]>z[b] || (z[a]==z[b] && a<b);});
  auto root=[&](int a){while(p[a]!=a){p[a]=p[p[a]];a=p[a];} return a;};
  for(int c:idx){
   if(z[c]<=0) break;
   p[c]=c;
   for(int i=-1;i<=1;i++) for(int j=-1;j<=1;j++){
    int k=c+i*n+j;
    if(k<0||k>=m||c%n+j<0||c%n+j>=n||p[k]<0)continue;
    int a=root(c),b=root(k);
    if(a==b)continue;
    if(z[a]<z[b]||(z[a]==z[b]&&a>b))std::swap(a,b);
    p[b]=a; saddle[b]=c;
   }
  }
  int peak=idx[0],second=peak,count=1;
  float best=0;
  for(int c:idx){
   if(z[c]<z[peak]*0.50)break;
   if(saddle[c]<0||root(c)!=peak)continue;
   float drop=z[c]-z[saddle[c]];
   if(drop>=z[peak]*0.25) count++;
   if(drop>best){best=drop;second=c;}
  }
  int col=saddle[second];
  printf("%s %d %.1f %.1f %.1f %d %d %d %d %d %d\n",av[arg],count,best,z[second],col>=0?z[col]:0,peak%n,peak/n,second%n,second/n,col%n,col/n);
 }
}
