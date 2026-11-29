"""Execute real IOS IP/socket entry points; offline must dispatch no DNS/socket work."""
import argparse
import re
import shutil
import subprocess
import tempfile
from pathlib import Path


def function(source, signature):
    start = source.index(signature)
    return source[start:source.index('\n}', start) + 2]



def check_session_network_config(root):
    header = (root / 'Source/Core/Core/IOS/Network/NCD/WiiNetConfig.h').read_text()
    source = (root / 'Source/Core/Core/IOS/Network/NCD/WiiNetConfig.cpp').read_text()
    program = r'''
#include <cassert>
#include <cstring>
#include <array>
#include <string>
#include "Common/CommonTypes.h"
bool online=false;
unsigned profiles=0;
extern "C" bool neostation_dolphin_wiimmfi_network_allowed() { return online; }
extern "C" void neostation_dolphin_wiimmfi_observe(s32 event) {
  assert(event==8 && online); ++profiles;
}
'''
    # Use the real packed config layout. Expose its data only to this fixture.
    program += header.replace('#pragma once', '').replace('private:', 'public:')
    program += r'''
namespace Memory {
class MemoryManager {
public:
  mutable std::string data;
  void CopyToEmu(u32 address,const void* source,size_t length) {
    assert(address==16); data.assign(static_cast<const char*>(source),length);
  }
};
}
namespace IOS::HLE::FS {
enum class Mode { ReadWrite };
struct Modes { Mode a,b,c; };
class FileSystem {
public:
  unsigned deletes=0, writes=0;
  void Delete(int,int,const std::string&) { ++deletes; }
  void CreateFullPath(int,int,const std::string&,int,Modes) {}
  FileSystem* CreateAndOpenFile(int,int,const std::string&,Modes) { return this; }
  template<typename T> bool Write(const T*,int) { ++writes; return true; }
};
}
#define ERROR_LOG_FMT(...) (void)0
namespace IOS::HLE::Net {
constexpr int PID_NCD=0;
static const std::string CONFIG_PATH="fixture";
WiiNetConfig::WiiNetConfig() = default;
'''
    for signature in ('void WiiNetConfig::WriteToMem(', 'void WiiNetConfig::WriteConfig(',
                      'void WiiNetConfig::ResetConfig('):
        program += function(source, signature) + '\n'
    program += '}\n'
    program += r'''
int main() {
  using namespace IOS::HLE::Net;
  WiiNetConfig config;
  auto& original=config.m_data;
  std::memset(&original,0xa5,sizeof original); // Old Wi-Fi / proxy / static IP profile
  original.connType=WiiNetConfig::ConfigData::IF_WIFI;
  const auto backup=original;
  Memory::MemoryManager memory;
  IOS::HLE::FS::FileSystem disk;
  for (unsigned i=0;i<100;++i) {
    online=false; config.WriteToMem(memory,16);
    assert(memory.data.size()==sizeof original &&
           std::memcmp(memory.data.data(),&backup,sizeof backup)==0);
    online=true; config.WriteToMem(memory,16);
    WiiNetConfig::ConfigData expected{};
    expected.version=original.version;
    expected.linkTimeout=original.linkTimeout;
    expected.nwc24Permission=original.nwc24Permission;
    expected.connType=WiiNetConfig::ConfigData::IF_WIRED;
    expected.connection[0].flags=ConnectionSettings::WIRED_IF | ConnectionSettings::DNS_DHCP |
        ConnectionSettings::IP_DHCP | ConnectionSettings::CONNECTION_SELECTED |
        ConnectionSettings::CONNECTION_TEST_OK;
    assert(memory.data.size()==sizeof expected &&
           std::memcmp(memory.data.data(),&expected,sizeof expected)==0);
    assert(std::memcmp(&original,&backup,sizeof backup)==0);
    config.WriteConfig(&disk);
    assert(!disk.writes && !disk.deletes);
    assert(profiles==i+1);
  }
  config.ResetConfig(&disk);
  assert(!disk.writes && !disk.deletes);
  online=false;
  config.ResetConfig(&disk);
  assert(disk.writes==1 && disk.deletes==1);
}
'''
    with tempfile.TemporaryDirectory() as temp:
        cpp=Path(temp)/'network_config.cpp'
        cpp.write_text(program)
        binary=Path(temp)/'network_config'
        compiler=shutil.which('clang++') or shutil.which('c++')
        subprocess.run([compiler,'-std=c++20','-Wall','-Wextra','-Werror','-DIPHONEOS',
                        '-I',str(root/'Source/Core'),str(cpp),'-o',str(binary)],check=True)
        subprocess.run([str(binary)],check=True)
    print('PASS: real Wii network config, session-only DHCP, 100 offline/online cycles and guest writes/reset stay in memory')

def check_endpoint_roles():
    """Run the shipped endpoint classifier: roles and steps only, no names out."""
    core = (Path(__file__).resolve().parents[1] /
            'packages/dolphin_internal_bridge/core/NeoStationWiimmfi.inc').read_text()
    begin = core.index('// WIIMMFI_ENDPOINT_ROLES_BEGIN')
    block = core[begin:core.index('// WIIMMFI_ENDPOINT_ROLES_END', begin)]
    program = r"""
#include <algorithm>
#include <array>
#include <atomic>
#include <cassert>
#include <cctype>
#include <cstdint>
#include <cstring>
#include <initializer_list>
#include <string>
#include <string_view>
bool online=true;
extern "C" bool neostation_dolphin_wiimmfi_network_allowed() { return online; }
std::array<std::atomic<uint32_t>, 9> g_wiimmfi_network_events{};
extern "C" void neostation_dolphin_wiimmfi_observe(int32_t event) {
  if (online) g_wiimmfi_network_events[event].fetch_add(1);
}
""" + block
    for signature in ('void neostation_dolphin_wiimmfi_observe_lookup(',
                      'void neostation_dolphin_wiimmfi_observe_connect(',
                      'void neostation_dolphin_wiimmfi_observe_transfer(',
                      'void neostation_dolphin_wiimmfi_observe_socket_failure('):
        program += function(core, 'extern "C" ' + signature) + '\n'
    program += r"""
int role(const char* host, int expected_provider) {
  int32_t provider=-1;
  const int32_t result=DOLWiimmfiHostRole(host,&provider);
  assert(provider==expected_provider);
  return result;
}
uint32_t count(int32_t r, int32_t metric) {
  return g_wiimmfi_role_events[r*kWiimmfiMetricCount+metric].load();
}
int main() {
  // Public service names only: a trailing dot and case are normalized.
  assert(role("NASWII.wiimmfi.de.",0)==kWiimmfiRoleAuthentication);
  assert(role("main.nas.wiimmfi.de",0)==kWiimmfiRoleAuthentication);
  assert(role("gpcm.gs.wiimmfi.de",0)==kWiimmfiRoleProfile);
  assert(role("gpsp.gs.wiimmfi.de",0)==kWiimmfiRoleSearch);
  assert(role("mariokartwii.available.gs.wiimmfi.de",0)==kWiimmfiRolePresence);
  assert(role("mariokartwii.master.gs.wiimmfi.de",0)==kWiimmfiRolePresence);
  assert(role("mariokartwii.natneg2.gs.wiimmfi.de",0)==kWiimmfiRoleNatNegotiation);
  assert(role("mariokartwii.ms19.gs.wiimmfi.de",0)==kWiimmfiRoleBrowser);
  assert(role("gamestats2.gs.wiimmfi.de",0)==kWiimmfiRoleStatistics);
  assert(role("mariokartwii.sake.gs.wiimmfi.de",0)==kWiimmfiRoleStorage);
  assert(role("wiimmfi.de",0)==kWiimmfiRoleOtherServer);
  assert(role("conntest.nintendowifi.net",1)==kWiimmfiRoleConnectionTest);
  assert(role("naswii.nintendowifi.net",1)==kWiimmfiRoleAuthentication);
  assert(role("gpcm.gs.gamespy.com",1)==kWiimmfiRoleProfile);
  assert(role("notwiimmfi.de",2)==kWiimmfiRoleOtherServer);
  assert(role("msx.example.org",2)==kWiimmfiRoleOtherServer);
  assert(role("",2)==kWiimmfiRoleNone && role(nullptr,2)==kWiimmfiRoleNone);
  const uint32_t nas=0x0100000a, profile=0x0200000a, peer=0x0300000a;
  for (int cycle=0; cycle<100; ++cycle) {
    DOLWiimmfiResetEndpoints();
    for (auto& counter : g_wiimmfi_network_events) counter=0;
    online=false;
    neostation_dolphin_wiimmfi_observe_lookup("naswii.wiimmfi.de",&nas,1);
    neostation_dolphin_wiimmfi_observe_connect(40,nas,80,true,0);
    neostation_dolphin_wiimmfi_observe_transfer(40,0,0,true,false,64);
    for (int step=0; step<6; ++step) assert(DOLWiimmfiStepState(step)==0);
    assert(!g_wiimmfi_endpoint_cursor && !g_wiimmfi_socket_cursor);
    online=true;
    // A failed Wiimmfi lookup with no success is a DNS failure step.
    neostation_dolphin_wiimmfi_observe_lookup("naswii.wiimmfi.de",nullptr,0);
    assert(DOLWiimmfiStepState(1)==3 && DOLWiimmfiStepState(2)==3);
    neostation_dolphin_wiimmfi_observe_lookup("naswii.wiimmfi.de",&nas,1);
    neostation_dolphin_wiimmfi_observe_lookup("conntest.nintendowifi.net",&nas,1);
    assert(DOLWiimmfiStepState(1)==2 && g_wiimmfi_lookup_events[2]==0);
    // The newest lookup names an address shared by several HTTP services.
    neostation_dolphin_wiimmfi_observe_lookup("naswii.wiimmfi.de",&nas,1);
    neostation_dolphin_wiimmfi_observe_connect(40,nas,80,true,1);
    assert(DOLWiimmfiStepState(2)==1);
    neostation_dolphin_wiimmfi_observe_transfer(40,0,0,true,true,300);
    neostation_dolphin_wiimmfi_observe_transfer(40,0,0,true,false,0);
    assert(DOLWiimmfiStepState(2)==1);
    neostation_dolphin_wiimmfi_observe_transfer(40,0,0,true,false,512);
    assert(DOLWiimmfiStepState(2)==2 && count(kWiimmfiRoleAuthentication,kWiimmfiMetricReceived)==1);
    // Fixed GameSpy ports identify services even by address literal.
    neostation_dolphin_wiimmfi_observe_connect(41,profile,29900,true,2);
    assert(DOLWiimmfiStepState(3)==3);
    neostation_dolphin_wiimmfi_observe_connect(41,profile,29900,true,0);
    neostation_dolphin_wiimmfi_observe_transfer(41,0,0,true,false,96);
    assert(DOLWiimmfiStepState(3)==2);
    neostation_dolphin_wiimmfi_observe_socket_failure(41);
    assert(DOLWiimmfiStepState(3)==2);
    neostation_dolphin_wiimmfi_observe_transfer(42,profile,27901,false,true,20);
    assert(DOLWiimmfiStepState(4)==1);
    neostation_dolphin_wiimmfi_observe_transfer(42,profile,27901,false,false,20);
    assert(DOLWiimmfiStepState(4)==2);
    // Datagrams to an address no lookup produced are another player.
    neostation_dolphin_wiimmfi_observe_transfer(42,peer,51234,false,true,40);
    assert(DOLWiimmfiStepState(5)==1);
    neostation_dolphin_wiimmfi_observe_transfer(42,peer,51234,false,false,40);
    assert(DOLWiimmfiStepState(5)==2);
    neostation_dolphin_wiimmfi_observe_transfer(43,peer,80,true,true,40);
    assert(count(kWiimmfiRoleOtherServer,kWiimmfiMetricSent)==1 && DOLWiimmfiStepState(5)==2);
    // The original Nintendo/GameSpy domains reveal an image not patched for Wiimmfi.
    neostation_dolphin_wiimmfi_observe_lookup("naswii.nintendowifi.net",nullptr,0);
    assert(g_wiimmfi_lookup_events[3]==1);
    assert(g_wiimmfi_network_events[0]==3 && g_wiimmfi_network_events[1]==2);
  }
  // A reused descriptor takes its new role; the bounded table recycles slots.
  DOLWiimmfiResetEndpoints();
  for (int fd=100; fd<140; ++fd) DOLWiimmfiRememberSocket(fd,kWiimmfiRoleStorage);
  assert(DOLWiimmfiSocketRole(139)==kWiimmfiRoleStorage && DOLWiimmfiSocketRole(100)==kWiimmfiRoleNone);
  DOLWiimmfiRememberSocket(139,kWiimmfiRoleProfile);
  assert(DOLWiimmfiSocketRole(139)==kWiimmfiRoleProfile);
}
"""
    with tempfile.TemporaryDirectory() as temp:
        cpp = Path(temp) / 'roles.cpp'
        cpp.write_text(program)
        binary = Path(temp) / 'roles'
        compiler = shutil.which('clang++') or shutil.which('c++')
        subprocess.run([compiler, '-std=c++20', '-Wall', '-Wextra', '-Werror', str(cpp), '-o', str(binary)],
                       check=True)
        subprocess.run([str(binary)], check=True)
    print('PASS: shipped endpoint roles, steps and offline no-op x100; names and addresses stay unexported')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--upstream', type=Path, required=True)
    root = parser.parse_args().upstream
    check_session_network_config(root)
    check_endpoint_roles()
    top = (root / 'Source/Core/Core/IOS/Network/IP/Top.cpp').read_text()
    socket = (root / 'Source/Core/Core/IOS/Network/Socket.cpp').read_text()
    ioctl = function(top, 'std::optional<IPCReply> NetIPTopDevice::IOCtl(')
    ioctlv = function(top, 'std::optional<IPCReply> NetIPTopDevice::IOCtlV(')
    new_socket = function(socket, 's32 WiiSockMan::NewSocket(')
    logger = (root / 'Source/Core/Common/Logging/LogManager.cpp').read_text()
    resolver = function(top, 'IPCReply NetIPTopDevice::HandleGetAddressInfoRequest(')
    hints = resolver[resolver.index('  addrinfo hints'):resolver.index('  // getaddrinfo allows')]
    constants = sorted(set(re.findall(r'case (IOCTL\w+):', ioctl + ioctlv)))
    core = (Path(__file__).resolve().parents[1] /
            'packages/dolphin_internal_bridge/core/NeoStationWiimmfi.inc').read_text()
    policy = function(core, 'extern "C" bool neostation_dolphin_wiimmfi_network_allowed()')
    policy += '\n' + function(core, 'extern "C" bool neostation_dolphin_wiimmfi_network_request()')
    program = r'''
#include <atomic>
#include <optional>
#include <cassert>
#include <cstdint>
#include <array>
#include <string>
#include <vector>
using s32=int32_t;
int host_work=0;
int socket_observations=0;
extern "C" void neostation_dolphin_wiimmfi_observe(s32 event) {
  assert(event==2); ++socket_observations;
}
std::atomic<bool> g_wiimmfi_network_allowed{false};
// Defined with the real counting gate in the policy translation unit.
extern std::atomic<uint32_t> g_wiimmfi_offline_refusals;
extern "C" bool neostation_dolphin_wiimmfi_network_request();
constexpr int SO_ENETUNREACH=28,SO_EAFNOSUPPORT=5,SO_EPROTONOSUPPORT=6,SO_EPROTOTYPE=7;
constexpr int AF_INET=2,AF_INET6=10,IPC_SUCCESS=0,IPC_EACCES=-1;
namespace Core { bool WantsDeterminism() {return false;} }
namespace Common::Log { enum class LogType {IOS_NET}; }
struct IPCReply { int value; explicit IPCReply(int v):value(v){} };
struct Request { int request; template<class... T> void DumpUnknown(T...) const {} };
using IOCtlRequest=Request; using IOCtlVRequest=Request;
int socket(int,int,int) {++host_work;return 43;}
struct WiiSockMan {
  s32 NewSocket(s32,s32,s32);
  int AddSocket(int fd,bool) {assert(fd==43);return fd;}
};
struct addrinfo {
  int ai_flags, ai_family, ai_socktype, ai_protocol, ai_addrlen;
  void *ai_addr, *ai_canonname, *ai_next;
};
struct ResolverVector { unsigned address, size; };
struct ResolverMemory {
  mutable unsigned fields=0;
  unsigned Read_U32(unsigned offset) const { assert(offset<16); ++fields; return offset/4+4; }
};
'''
    program += '''void CheckResolverHints(unsigned size) {
  ResolverMemory memory;
  struct { std::vector<ResolverVector> in_vectors; } request{{{0, 0}, {0, 0}, {0, size}}};
''' + hints + '''
  assert(!hints.ai_addrlen && !hints.ai_addr && !hints.ai_next && !hints.ai_canonname);
  if (size >= 16) {
    assert(hints_valid && memory.fields==4 && hints.ai_flags==4 && hints.ai_family==5 &&
           hints.ai_socktype==6 && hints.ai_protocol==7);
  } else {
    assert(!hints_valid && memory.fields==0);
  }
}
'''
    # Keep the real policy in its own translation unit, like the Core bridge.
    # The logger imports it weakly on Apple; ELF uses the equivalent weak symbol.
    program += r'''
#ifdef __APPLE__
extern "C" bool neostation_dolphin_wiimmfi_network_allowed() __attribute__((weak_import));
#else
extern "C" bool neostation_dolphin_wiimmfi_network_allowed() __attribute__((weak));
#endif
'''
    program += '\nenum { ' + ','.join(constants) + ' };\n'
    handlers = set(re.findall(r'(Handle\w+)\(', ioctl + ioctlv))
    handlers.update(re.findall(r'&NetIPTopDevice::(Handle\w+)', ioctl + ioctlv))
    program += 'struct NetIPTopDevice {\n'
    for name in sorted(handlers):
        program += f'IPCReply {name}(const Request&) {{++host_work;return IPCReply(77);}}\n'
    program += '''
  int GetSystem() const {return 0;} const char* GetDeviceName()const{return "test";}
  template<class F> IPCReply LaunchAsyncTask(F,const Request&) {++host_work;return IPCReply(77);}
  std::optional<IPCReply> IOCtl(const IOCtlRequest&);
  std::optional<IPCReply> IOCtlV(const IOCtlVRequest&);
};
'''
    program += ioctl + '\n' + ioctlv + '\n' + new_socket + '\n'
    program += r'''
using LogLevel=int; using LogType=int;
int log_formats=0, log_writes=0;
constexpr char LOG_LEVEL_TO_CHAR[]="N";
namespace fmt { template<class... T> std::string format(T...) {++log_formats;return "public fixture";} }
struct Listener { void Log(LogLevel,const char*) {++log_writes;} };
struct LogManager {
  struct Entry { bool m_enable=true; };
  Entry m_log[1]; Listener listener;
  std::array<int,1> m_listener_ids{0};
  std::array<Listener*,1> m_listeners{&listener};
  LogLevel GetLogLevel() const {return 0;}
  const char* GetTimestamp()const{return "test";}
  const char* GetShortName(LogType)const{return "test";}
  bool IsEnabled(LogType,LogLevel)const;
  void LogWithFullPath(LogLevel,LogType,const char*,int,const char*);
};
'''
    program += function(logger, 'bool LogManager::IsEnabled(') + '\n'
    program += function(logger, 'void LogManager::LogWithFullPath(') + '\n'
    program += f'constexpr unsigned REFUSED_PER_CYCLE={len(constants) + 1};\n'
    program += 'int main(){NetIPTopDevice top;WiiSockMan sockets;for(unsigned size:{0, 8, 15, 16, 32}) CheckResolverHints(size);\n'
    program += 'for(int cycle=0;cycle<100;++cycle){g_wiimmfi_network_allowed=false;int before=host_work;\n'
    for constant in constants:
        target = 'IOCtlV' if constant.startswith('IOCTLV') else 'IOCtl'
        program += f'assert(top.{target}(Request{{{constant}}})->value==-SO_ENETUNREACH);\n'
    program += '''
  assert(sockets.NewSocket(2,1,0)==-SO_ENETUNREACH);assert(host_work==before);
  assert(socket_observations==cycle);
  // Every refused request is counted: the session can then say why the game
  // reports a network start failure (Mario Kart Wii: error 50130).
  assert(g_wiimmfi_offline_refusals==unsigned(cycle+1)*REFUSED_PER_CYCLE);
  g_wiimmfi_network_allowed=true;
  assert(top.IOCtl(Request{IOCTL_SO_GETHOSTBYNAME})->value==77);
  assert(sockets.NewSocket(2,1,0)==43);assert(host_work==before+2);
  assert(socket_observations==cycle+1);
  assert(sockets.NewSocket(99,1,0)==-SO_EAFNOSUPPORT);
  assert(g_wiimmfi_offline_refusals==unsigned(cycle+1)*REFUSED_PER_CYCLE);
}
  LogManager logger;
  for(int cycle=0;cycle<100;++cycle) {
    g_wiimmfi_network_allowed=true;
    assert(!logger.IsEnabled(0,0));
    logger.LogWithFullPath(0,0,"fixture",1,"public diagnostic");
    assert(log_writes==cycle && log_formats==cycle);
    g_wiimmfi_network_allowed=false;
    assert(logger.IsEnabled(0,0));
    logger.LogWithFullPath(0,0,"fixture",1,"public diagnostic");
    assert(log_writes==cycle+1 && log_formats==cycle+1);
  }
}
'''
    with tempfile.TemporaryDirectory() as temp:
        source = Path(temp) / 'offline.cpp'
        binary = Path(temp) / 'offline'
        source.write_text(program)
        policy_source = Path(temp) / 'policy.cpp'
        policy_source.write_text('#include <atomic>\n#include <cstdint>\n'
                                 'extern std::atomic<bool> g_wiimmfi_network_allowed;\n'
                                 'std::atomic<uint32_t> g_wiimmfi_offline_refusals{0};\n' + policy)
        compiler = shutil.which('clang++') or shutil.which('c++')
        subprocess.run([compiler, '-std=c++20', '-Werror', '-DIPHONEOS',
                        str(source), str(policy_source), '-o', str(binary)], check=True)
        subprocess.run([str(binary)], check=True)
    print(f'PASS: real IOS IP/IOCtlV/NewSocket offline gates, {len(constants)} requests x100; zero host work offline, every refusal counted')
    print('PASS: actual logger entry points suppress formatting/listeners online and restore offline x100')
    print('PASS: Wii resolver hints initialize Darwin output-only members and read only the four input fields')


if __name__ == '__main__':
    main()
