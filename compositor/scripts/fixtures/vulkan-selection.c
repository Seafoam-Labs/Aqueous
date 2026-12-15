// SPDX-License-Identifier: MIT
#include <assert.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <unistd.h>
#include <vulkan/vulkan.h>
#include <xf86drm.h>
#include <xf86drmMode.h>

struct wlr_backend { int fd; };
struct wlr_vk_instance {
    size_t refs;
    VkInstance instance;
    VkDebugUtilsMessengerEXT messenger;
    struct { PFN_vkDestroyDebugUtilsMessengerEXT destroyDebugUtilsMessengerEXT; } api;
};
struct wlr_vk_device {
    struct wlr_vk_instance *instance;
    VkPhysicalDevice phdev;
    int drm_fd;
};
struct wlr_renderer {
    struct wlr_vk_device *dev;
    struct { bool timeline; } features;
};
struct wlr_vk_renderer_candidates;
static unsigned live_instances, live_devices, device_fail, renderer_fail;
static bool inaccessible_first, enumerate_fail;
static int connected_a, connected_b;
static int open_fds;
static VkPhysicalDeviceType second_type = VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU;
static unsigned available = 0x7e;
#define WLR_ERROR 0
#define WLR_INFO 1
#define wlr_log(...) ((void)0)
#define wlr_log_errno(...) ((void)0)
static bool env_parse_bool(const char *name) { return getenv(name) && strcmp(getenv(name), "1") == 0; }
static int wlr_backend_get_drm_fd(struct wlr_backend *b) { return b->fd; }
static drmPciBusInfo pci_a = { .domain = 0, .bus = 1, .dev = 0, .func = 0 };
static drmPciBusInfo pci_b = { .domain = 0, .bus = 2, .dev = 0, .func = 0 };
static drmDevice gpu_a = { .bustype = DRM_BUS_PCI, .businfo = { .pci = &pci_a } };
static drmDevice gpu_b = { .bustype = DRM_BUS_PCI, .businfo = { .pci = &pci_b } };
static int fake_open(const char *path, int flags) {
    if (!strcmp(path, "/explicit-a") || (!strcmp(path, "/a") && !inaccessible_first)) { open_fds++; return 128; }
    if (!strcmp(path, "/explicit-b") || !strcmp(path, "/b")) { open_fds++; return 129; }
    if (!strcmp(path, "/card-a")) { open_fds++; return 130; }
    if (!strcmp(path, "/card-b")) { open_fds++; return 131; }
    return -1;
}
static int fake_close(int fd) { assert(fd >= 128); open_fds--; return 0; }
static int fake_fstat(int fd, struct stat *st) { st->st_rdev = makedev(226, fd); return 0; }
static int fake_drmGetNodeTypeFromFd(int fd) { return DRM_NODE_RENDER; }
static int fake_drmGetDevices2(uint32_t flags, drmDevicePtr *devices, int max) {
    if (!devices) return 2;
    static char *nodes[2][DRM_NODE_MAX] = {
        { [DRM_NODE_PRIMARY] = "/card-a", [DRM_NODE_RENDER] = "/a" },
        { [DRM_NODE_PRIMARY] = "/card-b", [DRM_NODE_RENDER] = "/b" },
    };
    for (int i = 0; i < 2; i++) {
        devices[i] = calloc(1, sizeof(*devices[i]));
        devices[i]->available_nodes = (1 << DRM_NODE_RENDER) | (1 << DRM_NODE_PRIMARY);
        devices[i]->nodes = nodes[i];
        devices[i]->bustype = DRM_BUS_PCI;
        devices[i]->businfo.pci = i == 0 ? &pci_a : &pci_b;
    }
    return 2;
}
static void fake_drmFreeDevices(drmDevicePtr *devices, int count) { for (int i = 0; i < count; i++) free(devices[i]); }
static drmModeRes *fake_drmModeGetResources(int fd) {
    drmModeRes *res = calloc(1, sizeof(*res));
    int connected = fd == 130 ? connected_a : connected_b;
    res->count_connectors = connected;
    res->connectors = calloc((size_t)(connected > 0 ? connected : 1), sizeof(*res->connectors));
    for (int i = 0; i < connected; i++) {
        res->connectors[i] = (uint32_t)(fd * 100 + i);
    }
    return res;
}
static void fake_drmModeFreeResources(drmModeRes *res) { free(res->connectors); free(res); }
static drmModeConnector *fake_drmModeGetConnectorCurrent(int fd, uint32_t connector_id) {
    drmModeConnector *conn = calloc(1, sizeof(*conn));
    conn->connection = DRM_MODE_CONNECTED;
    return conn;
}
static void fake_drmModeFreeConnector(drmModeConnector *conn) { free(conn); }
static int fake_drmGetDeviceFromDevId(dev_t id, uint32_t flags, drmDevicePtr *device) {
    if (id == makedev(226, 128)) { *device = &gpu_a; return 0; }
    if (id == makedev(226, 129)) { *device = &gpu_b; return 0; }
    *device = NULL;
    return -1;
}
static bool fake_drmDevicesEqual(drmDevicePtr a, drmDevicePtr b) {
    return a && b && a->bustype == DRM_BUS_PCI && b->bustype == DRM_BUS_PCI &&
        a->businfo.pci->domain == b->businfo.pci->domain &&
        a->businfo.pci->bus == b->businfo.pci->bus &&
        a->businfo.pci->dev == b->businfo.pci->dev &&
        a->businfo.pci->func == b->businfo.pci->func;
}
static void fake_drmFreeDevice(drmDevicePtr *device) { *device = NULL; }
#define open fake_open
#define close fake_close
#define fstat fake_fstat
#define drmGetNodeTypeFromFd fake_drmGetNodeTypeFromFd
#define drmGetDevices2 fake_drmGetDevices2
#define drmFreeDevices fake_drmFreeDevices
#define drmModeGetResources fake_drmModeGetResources
#define drmModeFreeResources fake_drmModeFreeResources
#define drmModeGetConnectorCurrent fake_drmModeGetConnectorCurrent
#define drmModeFreeConnector fake_drmModeFreeConnector
#define drmGetDeviceFromDevId fake_drmGetDeviceFromDevId
#define drmDevicesEqual fake_drmDevicesEqual
#define drmFreeDevice fake_drmFreeDevice

static struct wlr_vk_instance *vulkan_instance_create(bool debug) {
    struct wlr_vk_instance *ini = calloc(1, sizeof(*ini));
    ini->refs = 1; ini->instance = (VkInstance)ini; live_instances++; return ini;
}
void vkDestroyInstance(VkInstance ini, const VkAllocationCallbacks *alloc) { live_instances--; }
VkResult vkEnumeratePhysicalDevices(VkInstance ini, uint32_t *count, VkPhysicalDevice *devices) {
    if (enumerate_fail) return VK_ERROR_INITIALIZATION_FAILED;
    *count = 0;
    for (uintptr_t i = 1; i <= 6; i++) {
        if (!(available & (1u << i))) continue;
        if (devices) devices[*count] = (VkPhysicalDevice)i;
        (*count)++;
    }
    return VK_SUCCESS;
}
void vkGetPhysicalDeviceProperties(VkPhysicalDevice phdev, VkPhysicalDeviceProperties *props) {
    uintptr_t id = (uintptr_t)phdev;
    *props = (VkPhysicalDeviceProperties){
        .apiVersion = id == 5 ? VK_API_VERSION_1_0 : VK_API_VERSION_1_1,
        .deviceType = id == 1 ? VK_PHYSICAL_DEVICE_TYPE_CPU : id == 3 ?
            VK_PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU : id == 2 ? second_type : VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU,
    };
}
static bool phdev_drm_props(VkPhysicalDevice phdev, VkPhysicalDeviceDrmPropertiesEXT *props) {
    uintptr_t id = (uintptr_t)phdev;
    if (id == 1 || id == 6) return false;
    *props = (VkPhysicalDeviceDrmPropertiesEXT){ .hasRender = true, .renderMajor = 226,
        .renderMinor = (id == 3 || id == 4) ? 128 : 129 };
    return true;
}
static int vulkan_open_phdev_drm_fd(VkPhysicalDevice phdev) { return -1; }
static struct wlr_vk_device *vulkan_device_create(struct wlr_vk_instance *ini, VkPhysicalDevice phdev) {
    if (device_fail & (1u << (uintptr_t)phdev)) return NULL;
    struct wlr_vk_device *dev = calloc(1, sizeof(*dev));
    dev->instance = ini; dev->phdev = phdev; live_devices++; return dev;
}
static void vulkan_instance_destroy(struct wlr_vk_instance *ini);
static struct wlr_renderer *vulkan_renderer_create_for_device(struct wlr_vk_device *dev) {
    if (renderer_fail & (1u << (uintptr_t)dev->phdev)) {
        vulkan_instance_destroy(dev->instance); free(dev); live_devices--; return NULL;
    }
    struct wlr_renderer *r = calloc(1, sizeof(*r)); r->dev = dev; r->features.timeline = true; return r;
}
static void destroy_renderer(struct wlr_renderer *r) {
    vulkan_instance_destroy(r->dev->instance); free(r->dev); free(r); live_devices--;
}
void wlr_vk_renderer_candidates_destroy(struct wlr_vk_renderer_candidates *candidates);
#include "selection-functions.h"

static void check(struct wlr_backend *backend, bool software, const unsigned *expected, size_t count) {
    struct wlr_vk_renderer_candidates *c = wlr_vk_renderer_candidates_create(backend, software);
    assert(c && c->len <= 6);
    for (size_t i = 0; i < count; i++) {
        struct wlr_renderer *r = wlr_vk_renderer_candidates_next(c);
        assert(r && (uintptr_t)r->dev->phdev == expected[i]);
        assert(r->features.timeline == !env_parse_bool("WLR_RENDER_NO_EXPLICIT_SYNC"));
        destroy_renderer(r);
    }
    assert(!wlr_vk_renderer_candidates_next(c));
    assert(!wlr_vk_renderer_candidates_next(c));
    wlr_vk_renderer_candidates_destroy(c);
    assert(live_devices == 0 && live_instances == 0 && open_fds == 0);
}
#define CHECK(software, ...) do { unsigned ids[] = {__VA_ARGS__}; check(&backend, software, ids, sizeof(ids)/sizeof(*ids)); } while (0)
int main(void) {
    unsetenv("WLR_RENDER_DRM_DEVICE"); unsetenv("WLR_RENDERER_FORCE_SOFTWARE"); unsetenv("WLR_RENDER_NO_EXPLICIT_SYNC");
    unsetenv("AQUEOUS_RENDER_GPU_PREFERENCE");
    struct wlr_backend backend = { .fd = -1 };
    CHECK(true, 3, 4, 2, 6, 1); // Preferred GPU, alternate ICD, other GPUs, CPU last.
    CHECK(false, 3, 4, 2, 6);
    inaccessible_first = true; CHECK(true, 2, 3, 4, 6, 1); inaccessible_first = false;
    backend.fd = 129; CHECK(true, 2, 3, 4, 6, 1); backend.fd = -1;
    // A headless backend GPU must not win over the GPU driving the displays:
    // Chromium picks its GBM node by driver enumeration while Mesa EGL follows
    // the compositor's dmabuf main device (Seafoam-Labs/Aqueous#223).
    connected_b = 1;
    backend.fd = 128; CHECK(true, 2, 3, 4, 6, 1); backend.fd = -1;
    // The backend GPU keeps priority when it also drives connected outputs.
    connected_a = 1;
    backend.fd = 128; CHECK(true, 3, 4, 2, 6, 1); backend.fd = -1;
    // More connected outputs win when neither candidate is the backend device.
    connected_b = 2;
    CHECK(true, 2, 3, 4, 6, 1);
    // Without connected outputs the backend device, then the first accessible
    // render node, remain the fallback.
    connected_a = 0; connected_b = 0;
    backend.fd = 129; CHECK(true, 2, 3, 4, 6, 1); backend.fd = -1;
    CHECK(true, 3, 4, 2, 6, 1);
    // An inaccessible render node cannot win through its connected outputs.
    connected_a = 1; inaccessible_first = true;
    CHECK(true, 2, 3, 4, 6, 1);
    inaccessible_first = false; connected_a = 0;
    // Explicit device restrictions still override connected-output preference.
    connected_b = 1;
    setenv("WLR_RENDER_DRM_DEVICE", "/explicit-a", 1); CHECK(true, 3, 4);
    unsetenv("WLR_RENDER_DRM_DEVICE"); connected_b = 0;
    device_fail = 1u << 3; renderer_fail = 1u << 4; CHECK(true, 2, 6, 1);
    device_fail = 0x7c; renderer_fail = 0; CHECK(true, 1); CHECK(false); device_fail = 0;
    // A hybrid laptop favors the integrated GPU even when the backend uses a dGPU.
    second_type = VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU;
    setenv("AQUEOUS_RENDER_GPU_PREFERENCE", "integrated", 1); CHECK(true, 2, 3, 4, 6, 1);
    backend.fd = 129; CHECK(false, 2, 3, 4, 6); backend.fd = -1;
    device_fail = 1u << 2; CHECK(true, 3, 4, 6, 1); device_fail = 0;
    renderer_fail = 1u << 2; CHECK(false, 3, 4, 6); renderer_fail = 0;
    // No iGPU (MUX/discrete-only laptop) still starts on supported hardware.
    available &= ~(1u << 2); CHECK(false, 3, 4, 6); available = 0x7e;
    // Desktops prefer discrete devices, even if firmware/backend chose the iGPU.
    setenv("AQUEOUS_RENDER_GPU_PREFERENCE", "discrete", 1);
    backend.fd = 129; CHECK(true, 4, 6, 2, 3, 1); backend.fd = -1;
    // Preferred devices fail: retry the integrated/virtual GPUs, then software.
    device_fail = (1u << 4) | (1u << 6); CHECK(true, 3, 2, 1); device_fail = 0;
    // Same-type multi-GPU ordering still favors the backend and keeps alternate ICDs.
    second_type = VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU;
    backend.fd = 129; CHECK(true, 2, 4, 6, 3, 1); backend.fd = -1;
    second_type = VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU;
    available = 1u << 2; CHECK(false, 2); // Single integrated GPU desktop.
    available = 1u << 4; setenv("AQUEOUS_RENDER_GPU_PREFERENCE", "integrated", 1);
    CHECK(false, 4); // Single discrete GPU laptop.
    available = 0x7e;
    setenv("AQUEOUS_RENDER_GPU_PREFERENCE", "auto", 1); CHECK(true, 3, 4, 2, 6, 1);
    setenv("AQUEOUS_RENDER_GPU_PREFERENCE", "invalid", 1); CHECK(true, 3, 4, 2, 6, 1);
    // Explicit render selection overrides the opposite soft preference.
    setenv("AQUEOUS_RENDER_GPU_PREFERENCE", "integrated", 1);
    setenv("WLR_RENDER_DRM_DEVICE", "/explicit-a", 1); CHECK(true, 3, 4);
    device_fail = (1u << 3) | (1u << 4); CHECK(true); device_fail = 0;
    setenv("AQUEOUS_RENDER_GPU_PREFERENCE", "discrete", 1);
    setenv("WLR_RENDER_DRM_DEVICE", "/explicit-b", 1); CHECK(true, 2);
    setenv("WLR_RENDER_DRM_DEVICE", "/missing", 1); assert(!wlr_vk_renderer_candidates_create(&backend, true));
    unsetenv("WLR_RENDER_DRM_DEVICE");
    setenv("WLR_RENDERER_FORCE_SOFTWARE", "1", 1); CHECK(true, 1); CHECK(false);
    unsetenv("WLR_RENDERER_FORCE_SOFTWARE");
    unsetenv("AQUEOUS_RENDER_GPU_PREFERENCE");
    setenv("WLR_RENDER_NO_EXPLICIT_SYNC", "1", 1); CHECK(true, 3, 4, 2, 6, 1);
    unsetenv("WLR_RENDER_NO_EXPLICIT_SYNC");
    struct wlr_vk_renderer_candidates *c = wlr_vk_renderer_candidates_create(&backend, true);
    struct wlr_renderer *r = wlr_vk_renderer_candidates_next(c);
    wlr_vk_renderer_candidates_destroy(c);
    assert(r->dev->instance->refs == 1 && live_instances == 1); destroy_renderer(r);
    enumerate_fail = true; assert(!wlr_vk_renderer_candidates_create(&backend, true));
    assert(live_instances == 0 && live_devices == 0 && open_fds == 0);
    return 0;
}
