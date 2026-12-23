#include <irx.h>
#include <libsd.h>
#include <loadcore.h>
#include <sifcmd.h>
#include <sysclib.h>
#include <thbase.h>
#include <vblank.h>

libsd_IMPORTS_start
I_sceSdInit
I_sceSdSetParam
I_sceSdSetSwitch
I_sceSdSetAddr
I_sceSdSetCoreAttr
I_sceSdSetEffectAttr
I_sceSdVoiceTrans
I_sceSdVoiceTransStatus
libsd_IMPORTS_end

loadcore_IMPORTS_start
I_FlushDcache
loadcore_IMPORTS_end

sifcmd_IMPORTS_start
I_sceSifInitRpc
I_sceSifSetRpcQueue
I_sceSifRegisterRpc
I_sceSifRpcLoop
sifcmd_IMPORTS_end

sysclib_IMPORTS_start
I_memcpy
I_memset
sysclib_IMPORTS_end

thbase_IMPORTS_start
I_CreateThread
I_StartThread
I_GetThreadId
thbase_IMPORTS_end

vblank_IMPORTS_start
I_WaitVblankStart
vblank_IMPORTS_end
