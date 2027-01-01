// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

#include <linux/input-event-codes.h>
#include <wlr/render/pass.h>
#include <wlr/render/color.h>
#include <wlr/render/drm_syncobj.h>
#include <wlr/render/wlr_texture.h>
#include <xf86drm.h>
#include <libevdev/libevdev.h>
#include <libinput.h>
#include <libudev.h>
#include <wlr/types/wlr_output_layer.h>
#include <wlr/types/wlr_output_presentation.h>
#include <wlr/types/wlr_presentation_time.h>
#if !defined(WLR_AQUEOUS_PRESENTATION_VERSION) || WLR_AQUEOUS_PRESENTATION_VERSION != 1
#error "Aqueous requires the pinned wlroots presentation API"
#endif
#include <wlr/types/wlr_scene.h>
#include <wlr/types/wlr_compositor.h>
#include <wlr/types/wlr_cursor.h>
#if !defined(WLR_AQUEOUS_CURSOR_SCALE_VERSION) || WLR_AQUEOUS_CURSOR_SCALE_VERSION != 1
#error "Aqueous requires the pinned wlroots cursor sprite scale API"
#endif
#if !defined(WLR_AQUEOUS_CURSOR_INVERT_VERSION) || WLR_AQUEOUS_CURSOR_INVERT_VERSION != 1
#error "Aqueous requires the pinned wlroots cursor color inversion API"
#endif
#include <wlr/types/wlr_output.h>
#if !defined(WLR_AQUEOUS_CURSOR_PLANE_COMMIT_VERSION) || WLR_AQUEOUS_CURSOR_PLANE_COMMIT_VERSION != 1
#error "Aqueous requires the pinned wlroots cursor-plane commit API"
#endif
#include <wlr/types/wlr_fifo_v1.h>
#include <wlr/types/wlr_commit_timing_v1.h>
#include <wlr/types/wlr_xdg_dialog_v1.h>
#include <wlr/types/wlr_xdg_system_bell_v1.h>
#include <wlr/types/wlr_xdg_toplevel_drag_v1.h>
#include <wlr/types/wlr_xdg_toplevel_icon_v1.h>
#include <wlr/types/wlr_xdg_toplevel_tag_v1.h>
#include <wlr/backend/drm.h>
#include <wlr/types/wlr_drm_lease_v1.h>

#if !defined(WLR_AQUEOUS_COLOR_PIPELINE_VERSION) || WLR_AQUEOUS_COLOR_PIPELINE_VERSION != 1
#error "Aqueous requires the pinned wlroots color pipeline API"
#endif

#if !defined(WLR_AQUEOUS_DRM_LEASE_VERSION) || WLR_AQUEOUS_DRM_LEASE_VERSION != 1
#error "Aqueous requires the pinned wlroots DRM lease lifetime fixes"
#endif

#if !defined(WLR_AQUEOUS_TOPLEVEL_ICON_VERSION) || WLR_AQUEOUS_TOPLEVEL_ICON_VERSION != 1
#error "Aqueous requires the pinned wlroots toplevel icon fixes"
#endif

#if !defined(WLR_AQUEOUS_FIFO_VERSION) || WLR_AQUEOUS_FIFO_VERSION != 1
#error "Aqueous requires the pinned wlroots FIFO API"
#endif

#if !defined(WLR_AQUEOUS_OUTPUT_LAYER_PROMOTION_VERSION) || WLR_AQUEOUS_OUTPUT_LAYER_PROMOTION_VERSION != 3
#error "Aqueous requires the pinned wlroots output-layer promotion API"
#endif

struct wlr_scene_node;
void aqueous_scene_node_set_enabled(struct wlr_scene_node *node, int enabled);

#ifdef RIVER_VULKAN_EFFECTS
#include <vulkan/vulkan_core.h>
#include <wlr/render/vulkan.h>
#if !defined(WLR_AQUEOUS_VULKAN_SELECTION_VERSION) || WLR_AQUEOUS_VULKAN_SELECTION_VERSION != 1
#error "Vulkan effects require the pinned Aqueous Vulkan candidate API"
#endif
#if !defined(WLR_AQUEOUS_VULKAN_RECOVERY_VERSION) || WLR_AQUEOUS_VULKAN_RECOVERY_VERSION != 1
#error "Vulkan effects require the pinned Aqueous Vulkan recovery API"
#endif
#include <wlr/util/region.h>
#if !defined(WLR_AQUEOUS_RENDER_HOOK_VERSION) || WLR_AQUEOUS_RENDER_HOOK_VERSION != 12
#error "Vulkan effects require the pinned Aqueous wlroots render hook"
#endif
#endif

#include "icon_png.h"
