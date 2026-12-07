"""Execute production graphics parsing/apply/live ratio with real pinned enums.
The window is a double; there is no GPU or guest gameplay claim here.
"""
from pathlib import Path
import hashlib,json,re,shutil,subprocess,sys,tempfile
ROOT=Path(__file__).resolve().parents[1]
source=Path(sys.argv[1])
# Core gate form (Core 661): <control> --candidate-source <final preparation>. The final EmbeddedMemory.cs (the native
# file plus adapt_safe_point_compaction's EmbeddedHeapCompaction class) is compiled instead of the native copy, and its
# digest is bound; the class's two dependencies are stubbed (HostMemoryBudget, EmbeddedLaunchDiagnostics.Record).
# adapt_streaming_memory (after it) reads HostMemoryBudget.AvailableBytes too: stubbed at 0 (no process limit).
CANDIDATE=Path(sys.argv[sys.argv.index('--candidate-source')+1]) if '--candidate-source' in sys.argv else None
FINAL_MEMORY='src/Ryujinx.Library/EmbeddedMemory.cs'
if CANDIDATE:
 sys.path.insert(0,str(ROOT/'build-utils/melonx'))
 from adapt_safe_point_compaction import COMPACTION_CLASS
 # Core 707 (adapt_retention_chain) appends one journal call to the compaction class's first-frame step: it is
 # compared without it (once, exactly), and compiled against a no-op Library.RecordRetentionChain stub.
 from adapt_retention_chain import FIRST_FRAME_OLD,FIRST_FRAME_NEW
 final=(CANDIDATE/FINAL_MEMORY).read_text(encoding='utf-8-sig');native=(ROOT/'native/melonx/EmbeddedMemory.cs').read_text(encoding='utf-8-sig')
 # Core 745 (adapt_stall_compaction) adds the presentation-gap entry point to that class and one line to its resume
 # and session-end steps: it is compared without them (each once, exactly); what is compiled is the final file.
 from adapt_stall_compaction import FILE_PAIRS as STALL_PAIRS,MEMORY as STALL_MEMORY
 # Plan 748 (adapt_stall_compaction_drain_guard, after it) adds the drain guard to that entry point and to the compaction:
 # compared without it (each once, exactly, first); the final file is compiled against the collector's accessor (stubbed).
 sys.path.insert(0,str(ROOT/'test'))
 from melonx_adapter_control import ORDER
 # adapt_streaming_memory (after the drain guard) rewrites the gap compaction's admission and drain test in
 # EmbeddedMemory.cs: reversed first (the latest edit first), with melonx_adapter_control on that file alone.
 if 'adapt_streaming_memory' in ORDER:
  from melonx_adapter_control import reverse_present
  with tempfile.TemporaryDirectory(prefix='melonx-display-streaming-') as t:
   (Path(t)/FINAL_MEMORY).parent.mkdir(parents=True);(Path(t)/FINAL_MEMORY).write_text(final,encoding='utf-8')
   assert reverse_present(Path(t),'adapt_streaming_memory',only=[FINAL_MEMORY])==[FINAL_MEMORY]
   final=(Path(t)/FINAL_MEMORY).read_text(encoding='utf-8-sig')
 DRAIN_GUARD='adapt_stall_compaction_drain_guard' in ORDER
 if DRAIN_GUARD:
  from adapt_stall_compaction_drain_guard import FILE_PAIRS as GUARD_PAIRS,MEMORY as GUARD_MEMORY
  assert all(final.count(new)==1 for old,new in GUARD_PAIRS[GUARD_MEMORY]),'final EmbeddedMemory holds the drain guard once'
  for old,new in reversed(GUARD_PAIRS[GUARD_MEMORY]):final=final.replace(new,old,1)
 if all(final.count(new)==1 for old,new in STALL_PAIRS[STALL_MEMORY]):
  for old,new in reversed(STALL_PAIRS[STALL_MEMORY]):final=final.replace(new,old,1)
 RETENTION_CHAIN=final.count(FIRST_FRAME_NEW)==1
 if RETENTION_CHAIN:final=final.replace(FIRST_FRAME_NEW,FIRST_FRAME_OLD,1)
 assert final.count(COMPACTION_CLASS)==1 and final.replace(COMPACTION_CLASS,'',1).rstrip()==native.rstrip(),'final EmbeddedMemory is the native file plus the compaction class only'
with tempfile.TemporaryDirectory(prefix='melonx-display-') as d:
 w=Path(d)
 paths=['native/melonx/EmbeddedGraphicsSettings.cs','native/melonx/EmbeddedSessionCoordinator.cs','native/melonx/EmbeddedMemory.cs','native/melonx/EmbeddedPerformance.cs','native/melonx/EmbeddedNativeLibraries.cs']
 for p in paths:shutil.copyfile(CANDIDATE/FINAL_MEMORY if CANDIDATE and p=='native/melonx/EmbeddedMemory.cs' else ROOT/p,w/Path(p).name)
 sys.path.insert(0,str(ROOT/'build-utils/melonx'))
 from adapt_memory import apply
 allocator=w/'source/src/Ryujinx.Memory/DonatedMemory.cs';allocator.parent.mkdir(parents=True)
 if CANDIDATE:
  # The final preparation already holds the adapted allocator (adapt_memory); it is compiled as prepared.
  shutil.copyfile(CANDIDATE/'src/Ryujinx.Memory/DonatedMemory.cs',w/'DonatedMemory.cs');source=CANDIDATE
 else:
  shutil.copyfile(source/'src/Ryujinx.Memory/DonatedMemory.cs',allocator)
  apply(w/'source');shutil.move(allocator,w/'DonatedMemory.cs')
 enums=[]
 for name in ['AspectRatioExtensions','ScalingFilter','BackendThreading']:
  text=(source/'src/Ryujinx.Common/Configuration'/f'{name}.cs').read_text()
  enums.append(re.search(r'public enum \w+\s*\{[^}]*\}',text)[0])
 text=(source/'src/Ryujinx.Common/Configuration/VSyncMode.cs').read_text()
 enums.append(re.search(r'public enum \w+\s*\{[^}]*\}',text)[0])
 options=(source/'src/Ryujinx.Library/Options.cs').read_text()
 production=(ROOT/paths[0]).read_text()
 fields=[]
 for name in sorted(set(re.findall(r'options\.(\w+)\s*=',production))):
  m=re.search(r'public\s+([\w.]+)\s+'+name+r'\s*\{\s*get;',options);assert m,name
  fields.append('public '+m[1]+' '+name+' {get;set;}')
 (w/'test.csproj').write_text('<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><OutputType>Exe</OutputType><TargetFramework>net10.0</TargetFramework><AllowUnsafeBlocks>true</AllowUnsafeBlocks></PropertyGroup></Project>')
 (w/'Stubs.cs').write_text('''using System;using Ryujinx.Common.Configuration;
namespace Ryujinx.Memory {static class MemoryBlock {public static ulong GetPageSize()=>16384;}
// The donated allocator's kernel requests (adapt_uma_donor_and_diskcache_p20: discard and reuse; adapt_donor_kernel_zero:
// madvise). On this host the allocator asks the kernel nothing (not a Darwin kernel): the doubles refuse.
static class MemoryManagement {public static bool TryDiscard(nint address,ulong size)=>false;public static bool TryUndiscard(nint address,ulong size)=>false;}
static class MemoryManagerUnixHelper {public static int madvise(nint address,ulong size,int advice)=>-1;}'''+('''static class HostMemoryBudget {public static bool IsConstrained=>false;public static ulong FootprintBytes=>0;public static int DeviceAvailablePercent=>100;public static ulong AvailableBytes=>0;}''' if CANDIDATE else '')+'''}
namespace Ryujinx.Common.Logging {enum LogClass {Cpu} class Log {public void Print(LogClass c,string s){}} static class Logger {public static Log Warning=new();public static Log Info=new();}}
namespace Ryujinx.Common.Configuration {'''+''.join(enums)+'''}
namespace Ryujinx.Common {static class EmbeddedLaunchDiagnostics {public static void Fail(string a,string b,Exception e){}'''+('''public static void Record(string stage,string status,int code=0,string detail="",long performanceGeneration=0){}''' if CANDIDATE else '')+'''}'''+('''static class EmbeddedPerformanceDiagnostics {public static long RenderDrainInFlightMs()=>-1;}''' if CANDIDATE and DRAIN_GUARD else '')+'''}'''+('''
namespace Ryujinx.Library {static partial class Library {public static void RecordRetentionChain(string when){}}}''' if CANDIDATE and RETENTION_CHAIN else '')+'''
namespace Ryujinx.Library {
public class Options {'''+''.join(fields)+'''}
class Configuration {public AspectRatio AspectRatio {get;set;}}
// Same accessors as Ryujinx.HLE.PerformanceStatistics; frame time is 1000 / FPS.
class PerformanceStatistics {public double Fps,Fifo;public double GetGameFrameRate()=>Fps;public double GetGameFrameTime()=>1000/Fps;public double GetFifoPercent()=>Fifo;}
class Device {public Configuration Configuration=new();public PerformanceStatistics Statistics;}
// Ryujinx.HLE.Switch's present-cap entry point (Switch.cs:193).
class Switch {public int PresentTargetFps;public void SetUnboundedPresentTargetFps(int fps)=>PresentTargetFps=fps;}
class Window {public Device Device=new();}
class GameInfo {public string TitleId;}
static class GameInfoLoader {public static string NextTitle;public static bool Fail;public static GameInfo GetGameInfo(object fs,System.IO.Stream s,string ext){if(Fail)throw new Exception("metadata unavailable");return new GameInfo{TitleId=NextTitle};}}
partial class Library {
 internal static object _virtualFileSystem;
 internal static bool TestHogwarts(string path)=>EmbeddedIsHogwarts(path);
 static readonly object EmbeddedHostGate=new();
 internal static EmbeddedSessionCoordinator EmbeddedSessions=new();
 internal static Window _window;
 internal static Switch _emulationContext;
}}
''')
 (w/'Program.cs').write_text(r'''using System;using Ryujinx.Library;using Ryujinx.Common.Configuration;using System.Runtime.InteropServices;using Ryujinx.Memory;using Ryujinx.Common;
unsafe class Program {static void Main(){
int checks=0;void Check(bool v){if(!v)throw new Exception("display assertion "+checks);checks++;}
var defaults=EmbeddedGraphicsSettings.Parse("{}");Check(!defaults.OcclusionQuerySync&&!defaults.RelaxQueryFlushing);
var experiments=EmbeddedGraphicsSettings.Parse("{\"occlusionQuerySync\":true,\"relaxQueryFlushing\":true}");Check(experiments.OcclusionQuerySync&&experiments.RelaxQueryFlushing);
// adapt_adaptive_compile_worker: the second compile worker is off by default and only an explicit true turns it on.
Check(!defaults.SecondCompileWorker&&!experiments.SecondCompileWorker);
Check(EmbeddedGraphicsSettings.Parse("{\"secondCompileWorker\":true}").SecondCompileWorker&&!EmbeddedGraphicsSettings.Parse("{\"secondCompileWorker\":false}").SecondCompileWorker);
// adapt_readback_fence_queue was withdrawn (IPA 856): "readBackFences" still parses as a boolean and changes nothing.
EmbeddedGraphicsSettings.Parse("{\"readBackFences\":true}");EmbeddedGraphicsSettings.Parse("{\"readBackFences\":false}");
try{EmbeddedGraphicsSettings.Parse("{\"readBackFences\":1}");Check(false);}catch(InvalidOperationException){Check(true);}
Check(!EmbeddedGraphicsSettings.Parse("{}").OcclusionQuerySync);
string identityFile=System.IO.Path.GetTempFileName();try{
GameInfoLoader.NextTitle="0100f7e00c70e000";Check(Library.TestHogwarts(identityFile));
GameInfoLoader.NextTitle="0100F7E00C70E001";Check(!Library.TestHogwarts(identityFile));
GameInfoLoader.NextTitle=null;Check(!Library.TestHogwarts(identityFile));
GameInfoLoader.Fail=true;Check(!Library.TestHogwarts(identityFile));GameInfoLoader.Fail=false;
}finally{System.IO.File.Delete(identityFile);}
Check(!Library.TestHogwarts("/absent/rewindbox-game.nsp"));
var old=new Options {AspectRatio=AspectRatio.Fixed21x9,EnableHostMemoryBudgetTracking=false,EnableTextureRecompression=false};
EmbeddedGraphicsSettings.Parse("{}").Apply(old);
Check(old.AspectRatio==AspectRatio.Fixed21x9 && !old.EnableHostMemoryBudgetTracking && !old.EnableTextureRecompression);
// Build 531 regression: missing settings must not enable async draw-skipping
// (observed on Persona 5 Royal), and completed shaders must be cacheable.
var safeDefault = new Options {DisableShaderCache=true,EnableAsyncShaderCompilation=true};
EmbeddedGraphicsSettings.Parse("{}").Apply(safeDefault);
Check(!safeDefault.DisableShaderCache && !safeDefault.EnableAsyncShaderCompilation);
// Respect deliberate pre-existing per-game overrides; do not silently mutate
// migrated standalone profiles or already persisted user preferences.
var explicitOld = EmbeddedGraphicsSettings.Parse("{\"shaderCache\":false,\"asyncShaders\":true}")
    .Apply(new Options {DisableShaderCache=false,EnableAsyncShaderCompilation=false});
Check(explicitOld.DisableShaderCache && explicitOld.EnableAsyncShaderCompilation);
var explicitSafe = EmbeddedGraphicsSettings.Parse("{\"shaderCache\":true,\"asyncShaders\":false}")
    .Apply(new Options {DisableShaderCache=true,EnableAsyncShaderCompilation=true});
Check(!explicitSafe.DisableShaderCache && !explicitSafe.EnableAsyncShaderCompilation);
foreach(int ratio in new[]{0,1,2,3,4,5}) {
 var options=EmbeddedGraphicsSettings.Parse("{\"aspectRatio\":"+ratio+",\"hostMemoryBudget\":true,\"textureRecompression\":true}").Apply(new());
 Check((int)options.AspectRatio==ratio && options.EnableHostMemoryBudgetTracking && options.EnableTextureRecompression);
}
// Backend threading: an absent key means On, as the standalone forces before every
// launch whatever its saved config says; explicit false is the per-game escape hatch.
var threadedDefault=EmbeddedGraphicsSettings.Parse("{}").Apply(new(){BackendThreading=BackendThreading.On});
Check(threadedDefault.BackendThreading==BackendThreading.On);
// An Off base (an imported standalone config.json) is not honoured: standalone forces On.
var importedOff=EmbeddedGraphicsSettings.Parse("{}").Apply(new(){BackendThreading=BackendThreading.Off});
Check(importedOff.BackendThreading==BackendThreading.On);
var threadedOff=EmbeddedGraphicsSettings.Parse("{\"backendThreading\":false}").Apply(new(){BackendThreading=BackendThreading.On});
Check(threadedOff.BackendThreading==BackendThreading.Off);
var threadedOn=EmbeddedGraphicsSettings.Parse("{\"backendThreading\":true}").Apply(new(){BackendThreading=BackendThreading.Off});
Check(threadedOn.BackendThreading==BackendThreading.On);
// A game mode above 60 fps (a "120 FPS" exefs patch): "vsyncFps" is the emulated display's vblank rate through
// VSyncMode.Custom and CustomVSyncInterval, whatever "vsync" says and in either order; without it the base interval stays.
var fps120=EmbeddedGraphicsSettings.Parse("{\"vsyncFps\":120}").Apply(new(){VSyncMode=VSyncMode.Switch,CustomVSyncInterval=60});
Check(fps120.VSyncMode==VSyncMode.Custom && fps120.CustomVSyncInterval==120);
var fpsOverOff=EmbeddedGraphicsSettings.Parse("{\"vsync\":false,\"vsyncFps\":90}").Apply(new());
Check(fpsOverOff.VSyncMode==VSyncMode.Custom && fpsOverOff.CustomVSyncInterval==90);
var fpsBeforeOn=EmbeddedGraphicsSettings.Parse("{\"vsyncFps\":240,\"vsync\":true}").Apply(new());
Check(fpsBeforeOn.VSyncMode==VSyncMode.Custom && fpsBeforeOn.CustomVSyncInterval==240);
var noFps=EmbeddedGraphicsSettings.Parse("{\"vsync\":true}").Apply(new(){CustomVSyncInterval=120});
Check(noFps.VSyncMode==VSyncMode.Switch && noFps.CustomVSyncInterval==120);
var unbounded=EmbeddedGraphicsSettings.Parse("{\"vsync\":false}").Apply(new());
Check(unbounded.VSyncMode==VSyncMode.Unbounded);
foreach(var text in new[]{"{\"vsyncFps\":29}","{\"vsyncFps\":241}","{\"vsyncFps\":\"120\"}","{\"vsyncFps\":120.5}","{\"vsyncFps\":null}"}) {
 bool rejected=false;try{EmbeddedGraphicsSettings.Parse(text);}catch(Exception){rejected=true;}Check(rejected);
}
foreach(var text in new[]{"{\"aspectRatio\":-1}","{\"aspectRatio\":6}","{\"aspectRatio\":1.5}","{\"aspectRatio\":\"stretch\"}","{\"hostMemoryBudget\":1}","{\"textureRecompression\":null}","{\"showRamGraph\":true}","{\"backendThreading\":1}"}) {
 bool rejected=false;try{EmbeddedGraphicsSettings.Parse(text);}catch(Exception){rejected=true;}Check(rejected);
}
var restored=EmbeddedGraphicsSettings.Parse("{\"aspectRatio\":1,\"hostMemoryBudget\":false,\"textureRecompression\":false}").Apply(new(){EnableHostMemoryBudgetTracking=true,EnableTextureRecompression=true});
Check(!restored.EnableHostMemoryBudgetTracking && !restored.EnableTextureRecompression);
delegate* unmanaged<long,int,int> set=&Library.EmbeddedSetAspectRatio;
Check(set(1,5)==2);var generation=Library.EmbeddedSessions.Prepare();
Check(set(generation,5)==2);
// Game FPS for the RAM overlay: the same session gate as the live ratio.
delegate* unmanaged<long,double*,int,int> performance=&Library.EmbeddedPerformanceSnapshot;
double* fps=stackalloc double[3];
Check(performance(generation,null,3)==1 && performance(generation,fps,2)==1);
Check(performance(generation,fps,3)==2);Library._window=new();
Check(performance(generation,fps,3)==2);
Library._window.Device.Statistics=new();
Check(performance(generation,fps,3)==0 && fps[0]==0 && fps[1]==0 && fps[2]==0);
Library._window.Device.Statistics.Fps=59.94;Library._window.Device.Statistics.Fifo=37.5;
Check(performance(generation,fps,3)==0 && fps[0]==59.94 && fps[1]==1000/59.94 && fps[2]==37.5);
Library._window.Device.Statistics.Fps=double.NaN;Library._window.Device.Statistics.Fifo=double.PositiveInfinity;
Check(performance(generation,fps,3)==0 && fps[0]==0 && fps[1]==0 && fps[2]==0);
Library._window.Device.Statistics.Fps=30;
Check(performance(generation+1,fps,3)==2 && fps[0]==0);
// Unbounded-present cap: argument checks, no emulation context yet, live, stale.
delegate* unmanaged<long,int,int> presentCap=&Library.EmbeddedSetPresentTargetFps;
Check(presentCap(generation,0)==1 && presentCap(generation,1001)==1);
Check(presentCap(generation,120)==2);Library._emulationContext=new();
Check(presentCap(generation,120)==0 && Library._emulationContext.PresentTargetFps==120);
Check(presentCap(generation+1,60)==2 && Library._emulationContext.PresentTargetFps==120);
Check(set(generation,5)==0 && Library._window.Device.Configuration.AspectRatio==AspectRatio.Stretched);
Check(set(generation,0)==0 && Library._window.Device.Configuration.AspectRatio==AspectRatio.Fixed4x3);
Check(set(generation,6)==1 && Library._window.Device.Configuration.AspectRatio==AspectRatio.Fixed4x3);
Check(set(generation+1,1)==2 && Library._window.Device.Configuration.AspectRatio==AspectRatio.Fixed4x3);
Library.EmbeddedSessions.Stop(generation);Check(set(generation,5)==2 && performance(generation,fps,3)==2 && presentCap(generation,60)==2);
Library.EmbeddedSessions.CancelPrepared(generation);var second=Library.EmbeddedSessions.Prepare();
Check(set(generation,5)==2 && set(second,1)==0);
Library.EmbeddedSessions.CancelPrepared(second);
var region=(nint)NativeMemory.AlignedAlloc(65536,16384);
try {
 delegate* unmanaged<nint,ulong,int> offer=&Library.EmbeddedMemoryOffer;
 delegate* unmanaged<int> withdraw=&Library.EmbeddedMemoryWithdraw;
 delegate* unmanaged<ulong*,int,int> snapshot=&Library.EmbeddedMemorySnapshot;
 Check(offer(region+1,65536)==1);Check(offer(region,65535)==1);
 Check(offer(region,65536)==0);Check(offer(region,65536)==1);
 Check(DonatedMemory.TryAllocate(16384,out var block)&&block==region);
 *(byte*)block=123;
 Check(withdraw()==1 && DonatedMemory.Owns(block));
 Check(offer(region,65536)==1 && DonatedMemory.Owns(block));
 System.Threading.Tasks.Parallel.For(0,100,_=>{if(DonatedMemory.TryWithdraw()||!DonatedMemory.Owns(block))throw new Exception("live region withdrawn");});checks++;
 ulong* stats=stackalloc ulong[3];Check(snapshot(stats,3)==0 && stats[0]==65536 && stats[1]==16384 && stats[2]==1);
 Check(snapshot(stats,2)==1);Check(snapshot(null,3)==1);
 Check(DonatedMemory.Free(block));
 Check(DonatedMemory.TryAllocate(16384,out var reused)&&reused==block && *(byte*)reused==0);
 Check(DonatedMemory.Free(reused));
 var live=Library.EmbeddedSessions.Prepare();Check(withdraw()==2);Check(offer(region,65536)==2);
 Library.EmbeddedSessions.CancelPrepared(live);Check(withdraw()==0);
 Check(snapshot(stats,3)==0 && stats[0]==0 && stats[1]==0 && stats[2]==0);
 Check(offer(region,65536)==0 && withdraw()==0);
 Check(!DonatedMemory.TryAllocate(1,out _));
} finally {NativeMemory.AlignedFree((void*)region);}
// MoltenVK selection: only 0 and 1; the selected framework is the one that must
// exist; once a root is fixed the choice cannot change. Runs last: it fixes
// the process-wide native root.
bool Throws<T>(Action action) where T:Exception {try{action();return false;}catch(T){return true;}}
Check(Throws<ArgumentOutOfRangeException>(()=>EmbeddedNativeLibraries.SelectMoltenVk(2)));
EmbeddedNativeLibraries.SelectMoltenVk(1);Check(EmbeddedNativeLibraries.MoltenVk=="MeloNXMoltenVKStandalone");
var frameworks=System.IO.Directory.CreateTempSubdirectory("melonx-frameworks-").FullName;
foreach(var name in new[]{"MeloNXMoltenVK","MeloNXSDL3","MeloNXAvCodec","MeloNXAvUtil","MeloNXJitSupport"}) {
 System.IO.Directory.CreateDirectory(System.IO.Path.Combine(frameworks,name+".framework"));
 System.IO.File.WriteAllBytes(System.IO.Path.Combine(frameworks,name+".framework",name),new byte[16]);
}
// The standalone framework is missing: nothing is fixed, another choice is still possible.
Check(Throws<System.IO.FileNotFoundException>(()=>EmbeddedNativeLibraries.Configure(frameworks)));
EmbeddedNativeLibraries.SelectMoltenVk(0);Check(EmbeddedNativeLibraries.MoltenVk=="MeloNXMoltenVK");
// Every framework present: the root is fixed before loading (these stand-ins
// are not loadable), so MoltenVK can no longer be switched in this process.
Check(Throws<Exception>(()=>EmbeddedNativeLibraries.Configure(frameworks)));
Check(Throws<InvalidOperationException>(()=>EmbeddedNativeLibraries.SelectMoltenVk(1)));
EmbeddedNativeLibraries.SelectMoltenVk(0);Check(EmbeddedNativeLibraries.MoltenVk=="MeloNXMoltenVK");
Console.WriteLine($"PASS {checks} graphics, FPS snapshot, generation and real donated allocator cases; window double, no gameplay claim.");
}}''')
 result=subprocess.check_output(['dotnet','run','--project',str(w/'test.csproj'),'-c','Release'],text=True,stderr=subprocess.STDOUT,timeout=120)
 print(result)
 out=ROOT/'dist/melonx/display-checks.json';out.parent.mkdir(parents=True,exist_ok=True)
 out.write_text(json.dumps(dict(result='passed',summary=result,inputs={p:hashlib.sha256((ROOT/p).read_bytes()).hexdigest() for p in paths+['build-utils/melonx/adapt_memory.py',str(Path(__file__).relative_to(ROOT))]},gameplayTested=False,physicalDeviceTested=False,finalPreparationBound=CANDIDATE is not None,sourceKind='finalPreparation' if CANDIDATE else 'nativeSources',postimages={FINAL_MEMORY:hashlib.sha256((CANDIDATE/FINAL_MEMORY).read_bytes()).hexdigest()} if CANDIDATE else {}),indent=2)+'\n')
