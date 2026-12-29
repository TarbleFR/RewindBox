// Copyright 2026 RewindBox
// Licensed under GPL-2.0-or-later.
//
// Native Apple Metal 4 DisplayWindow + PluginAPI path hooks for GLideN64.
// Replaces mupen64plus_DisplayWindow.cpp and CommonAPIImpl_mupenplus.cpp
// with zero OpenGL / zero glsm / zero libretro environ_cb dependencies.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <string>

#include <Config.h>
#include <DisplayWindow.h>
#include <GLideN64.h>
#include <Graphics/Context.h>
#include <PluginAPI.h>
#include <RSP.h>
#include <VI.h>
#include <mupenplus/GLideN64_mupenplus.h>

#include "metal_ContextImpl.h"

extern size_t rdram_size;
extern void(*renderCallback)(int);

namespace MupenMetal {

using SwapFrameCallback = void (*)(id<MTLTexture> tex, uint32_t width, uint32_t height, uint64_t syncValue);

static SwapFrameCallback gSwapCallback = nullptr;
static std::string gUserDataDir = "./";
static std::string gUserCacheDir = "./";
static uint32_t gTargetWidth = 1280;
static uint32_t gTargetHeight = 960;

void SetMetalDisplayCallbacks(SwapFrameCallback swapCb,
                              const char* dataDir,
                              const char* cacheDir) {
    gSwapCallback = swapCb;
    gUserDataDir = (dataDir && dataDir[0]) ? std::string(dataDir) : "./";
    if (!gUserDataDir.empty() && gUserDataDir.back() != '/') gUserDataDir += '/';
    gUserCacheDir = (cacheDir && cacheDir[0]) ? std::string(cacheDir) : gUserDataDir;
    if (!gUserCacheDir.empty() && gUserCacheDir.back() != '/') gUserCacheDir += '/';
}

void SetMetalDisplayResolution(uint32_t width, uint32_t height) {
    gTargetWidth = std::clamp<uint32_t>(width, 320u, 3840u);
    gTargetHeight = std::clamp<uint32_t>(height, 240u, 2880u);
}

class MetalDisplayWindow final : public DisplayWindow {
public:
    MetalDisplayWindow() = default;
    ~MetalDisplayWindow() override = default;

private:
    bool _start() override {
        m_bFullscreen = true;
        m_screenWidth = gTargetWidth;
        m_screenHeight = gTargetHeight;
        _setBufferSize();
        m_heightOffset = 0;
        if (auto* ctx = MetalContextImpl::ActiveInstance()) {
            ctx->ensureDefaultFramebuffer(m_screenWidth, m_screenHeight);
        }
        return true;
    }

    void _stop() override {
        if (auto* ctx = MetalContextImpl::ActiveInstance()) {
            ctx->flushPendingWorkBlocking();
        }
    }

    void _restart() override {
        m_screenWidth = gTargetWidth;
        m_screenHeight = gTargetHeight;
        _setBufferSize();
        if (auto* ctx = MetalContextImpl::ActiveInstance()) {
            ctx->ensureDefaultFramebuffer(m_screenWidth, m_screenHeight);
        }
    }

    void _swapBuffers() override {
        if (renderCallback) {
            renderCallback(1);
        }
        if (auto* ctx = MetalContextImpl::ActiveInstance()) {
            ctx->ensureDefaultFramebuffer(m_screenWidth, m_screenHeight);
            uint64_t syncVal = 0;
            id<MTLTexture> tex = ctx->finishFrameAndGetDefaultTexture(&syncVal);
            if (gSwapCallback && tex) {
                gSwapCallback(tex, m_screenWidth, m_screenHeight, syncVal);
            }
        }
    }

    void _saveScreenshot() override {}
    void _saveBufferContent(graphics::ObjectHandle, CachedTexture*) override {}

    bool _changeWindow() override {
        return _resizeWindow();
    }

    bool _resizeWindow() override {
        m_screenWidth = (m_resizeWidth > 0) ? m_resizeWidth : gTargetWidth;
        m_screenHeight = (m_resizeHeight > 0) ? m_resizeHeight : gTargetHeight;
        _setBufferSize();
        m_heightOffset = 0;
        if (auto* ctx = MetalContextImpl::ActiveInstance()) {
            ctx->ensureDefaultFramebuffer(m_screenWidth, m_screenHeight);
        }
        return true;
    }

    void _readScreen(void** _pDest, long* _pWidth, long* _pHeight) override {
        if (_pDest) *_pDest = nullptr;
        if (_pWidth) *_pWidth = long(m_screenWidth);
        if (_pHeight) *_pHeight = long(m_screenHeight);
    }

    void _readScreen2(void* _dest, int* _width, int* _height, int /*_front*/) override {
        if (_width) *_width = int(m_screenWidth);
        if (_height) *_height = int(m_screenHeight);
        if (_dest) {
            if (auto* ctx = MetalContextImpl::ActiveInstance()) {
                ctx->readTextureRegionSync(0, 0, 0, m_screenWidth, m_screenHeight,
                                           MUPEN_MTL_FMT_RGBA, MUPEN_MTL_TYPE_UBYTE,
                                           _dest, size_t(m_screenWidth) * size_t(m_screenHeight) * 4u);
            }
        }
    }

    graphics::ObjectHandle _getDefaultFramebuffer() override {
        return graphics::ObjectHandle::null;
    }
};

} // namespace MupenMetal

DisplayWindow& DisplayWindow::get() {
    static MupenMetal::MetalDisplayWindow wnd;
    return wnd;
}

// ============================================================================
// GLideN64 PluginAPI native Metal path & GFX hooks
// ============================================================================

static void mupenMetalToWChar(const std::string& path, wchar_t* out) {
    if (!out) return;
    std::string clean = path;
    while (clean.size() > 1 && (clean.back() == '/' || clean.back() == '\\')) {
        clean.pop_back();
    }
    ::mbstowcs(out, clean.c_str(), PLUGIN_PATH_SIZE - 1);
    out[PLUGIN_PATH_SIZE - 1] = L'\0';
}

int PluginAPI::InitiateGFX(const GFX_INFO& _gfxInfo) {
    _initiateGFX(_gfxInfo);
    REG.SP_STATUS = _gfxInfo.SP_STATUS_REG;
    rdram_size = *_gfxInfo.RDRAM_SIZE;
    return TRUE;
}

void PluginAPI::GetUserDataPath(wchar_t* _strPath) {
    mupenMetalToWChar(MupenMetal::gUserDataDir, _strPath);
}

void PluginAPI::GetUserCachePath(wchar_t* _strPath) {
    mupenMetalToWChar(MupenMetal::gUserCacheDir, _strPath);
}

void PluginAPI::FindPluginPath(wchar_t* _strPath) {
    mupenMetalToWChar(MupenMetal::gUserDataDir, _strPath);
}

extern "C" void retroChangeWindow() {
    dwnd().setToggleFullscreen();
    dwnd().changeWindow();
}
