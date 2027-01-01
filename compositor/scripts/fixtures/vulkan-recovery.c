// Deterministic timeout and abandon checks for the bounded teardown wait API.
#include "render/vulkan.h"
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <wlr/util/log.h>

static const struct wlr_renderer_impl mock_vk_impl;
static const struct wlr_renderer_impl mock_other_impl;

bool wlr_renderer_is_vk(struct wlr_renderer *wlr_renderer) {
    return wlr_renderer != NULL && wlr_renderer->impl == &mock_vk_impl;
}

struct wlr_vk_renderer *vulkan_get_renderer(struct wlr_renderer *wlr_renderer) {
    assert(wlr_renderer_is_vk(wlr_renderer));
    struct wlr_vk_renderer *renderer;
    renderer = wl_container_of(wlr_renderer, renderer, wlr_renderer);
    return renderer;
}

const char *vulkan_strerror(VkResult result) { return "injected failure"; }

#include "recovery-functions.h"

static struct wlr_vk_device device;
static struct wlr_vk_renderer vk_renderer;
static unsigned wait_calls;
static unsigned wait_result_count;
static unsigned next_result;
static VkResult wait_results[8];
static uint64_t wait_timeouts[8];

static VkResult mock_wait(VkDevice dev, const VkSemaphoreWaitInfoKHR *info,
                          uint64_t timeout_ns) {
    assert(dev == device.dev);
    assert(info != NULL);
    assert(info->sType == VK_STRUCTURE_TYPE_SEMAPHORE_WAIT_INFO_KHR);
    assert(info->semaphoreCount == 1);
    assert(info->pSemaphores != NULL && info->pValues != NULL);
    assert(*info->pSemaphores == vk_renderer.timeline_semaphore);
    assert(*info->pValues == vk_renderer.last_submitted_point);
    assert(wait_calls < 8);
    wait_timeouts[wait_calls] = timeout_ns;
    wait_calls++;
    return next_result < wait_result_count ? wait_results[next_result++] : VK_TIMEOUT;
}

static void init(void) {
    memset(&device, 0, sizeof(device));
    memset(&vk_renderer, 0, sizeof(vk_renderer));
    vk_renderer.wlr_renderer.impl = &mock_vk_impl;
    vk_renderer.dev = &device;
    vk_renderer.timeline_semaphore = (VkSemaphore)(uintptr_t)0x1234;
    vk_renderer.last_submitted_point = 7;
    device.dev = (VkDevice)(uintptr_t)0xabcd;
    device.api.vkWaitSemaphoresKHR = mock_wait;
    wait_calls = 0;
    wait_result_count = 0;
    next_result = 0;
    memset(wait_results, 0, sizeof(wait_results));
    memset(wait_timeouts, 0, sizeof(wait_timeouts));
}

static void queue_results(const VkResult *results, unsigned count) {
    assert(count <= sizeof(wait_results) / sizeof(wait_results[0]));
    for (unsigned i = 0; i < count; i++)
        wait_results[i] = results[i];
    wait_result_count = count;
}

int main(void) {
    const uint64_t ms = 1000000ULL;
    struct wlr_renderer other = {.impl = &mock_other_impl};
    wlr_log_init(WLR_SILENT, NULL);

    init();
    assert(!wlr_vk_renderer_wait_idle_bounded(NULL, ms));
    assert(!wlr_vk_renderer_wait_idle_bounded(&other, ms));
    assert(wait_calls == 0);

    init();
    vk_renderer.last_submitted_point = 0;
    assert(wlr_vk_renderer_wait_idle_bounded(&vk_renderer.wlr_renderer, 0));
    assert(wait_calls == 0);

    init();
    wlr_vk_renderer_abandon(NULL);
    wlr_vk_renderer_abandon(&other);
    assert(!vk_renderer.abandoned);
    wlr_vk_renderer_abandon(&vk_renderer.wlr_renderer);
    assert(vk_renderer.abandoned);
    assert(!wlr_vk_renderer_wait_idle_bounded(&vk_renderer.wlr_renderer, 0));
    assert(wait_calls == 0);

    // Zero-timeout probe: one non-blocking query proves an idle or stalled
    // device before recovery spends a bounded budget.
    init();
    const VkResult timeout[] = {VK_TIMEOUT};
    queue_results(timeout, 1);
    assert(!wlr_vk_renderer_wait_idle_bounded(&vk_renderer.wlr_renderer, 0));
    assert(wait_calls == 1 && wait_timeouts[0] == 0);

    init();
    queue_results(timeout, 1);
    assert(!wlr_vk_renderer_wait_idle_bounded(&vk_renderer.wlr_renderer, 50 * ms));
    assert(wait_calls == 1 && wait_timeouts[0] == 50 * ms);

    init();
    queue_results(timeout, 1);
    assert(!wlr_vk_renderer_wait_idle_bounded(&vk_renderer.wlr_renderer, 250 * ms));
    assert(wait_calls == 1 && wait_timeouts[0] == 250 * ms);

    // Long budgets are split into 250ms slices and total no more than requested.
    init();
    const VkResult three_timeouts[] = {VK_TIMEOUT, VK_TIMEOUT, VK_TIMEOUT};
    queue_results(three_timeouts, 3);
    assert(!wlr_vk_renderer_wait_idle_bounded(&vk_renderer.wlr_renderer, 600 * ms));
    assert(wait_calls == 3);
    assert(wait_timeouts[0] == 250 * ms);
    assert(wait_timeouts[1] == 250 * ms);
    assert(wait_timeouts[2] == 100 * ms);
    assert(wait_timeouts[0] + wait_timeouts[1] + wait_timeouts[2] == 600 * ms);

    init();
    const VkResult timeout_then_success[] = {VK_TIMEOUT, VK_SUCCESS};
    queue_results(timeout_then_success, 2);
    assert(wlr_vk_renderer_wait_idle_bounded(&vk_renderer.wlr_renderer, 600 * ms));
    assert(wait_calls == 2);
    assert(wait_timeouts[0] == 250 * ms && wait_timeouts[1] == 250 * ms);

    init();
    const VkResult device_lost[] = {VK_ERROR_DEVICE_LOST};
    queue_results(device_lost, 1);
    assert(wlr_vk_renderer_wait_idle_bounded(&vk_renderer.wlr_renderer, 50 * ms));
    assert(wait_calls == 1 && wait_timeouts[0] == 50 * ms);

    init();
    const VkResult failure[] = {VK_ERROR_OUT_OF_HOST_MEMORY};
    queue_results(failure, 1);
    assert(!wlr_vk_renderer_wait_idle_bounded(&vk_renderer.wlr_renderer, 50 * ms));
    assert(wait_calls == 1 && wait_timeouts[0] == 50 * ms);

    printf("PASS: bounded Vulkan recovery wait (timeout slices, completion, device loss, abandon)\n");
    return 0;
}
