// SPDX-License-Identifier: GPL-3.0-only
#ifndef AQUEOUS_A11Y_ATSPI_H
#define AQUEOUS_A11Y_ATSPI_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define AQ_ATSPI_MAX_APPS 16
#define AQ_ATSPI_MAX_NODES_PER_APP 128
#define AQ_ATSPI_MAX_CANDIDATES_PER_APP 16
#define AQ_ATSPI_MAX_DEPTH 6
#define AQ_ATSPI_MAX_CHILDREN 32
#define AQ_ATSPI_MAX_PATH 512
#define AQ_ATSPI_MAX_STRING 256
#define AQ_ATSPI_MAX_BUS_NAME 256
#define AQ_ATSPI_MAX_ADDRESS 2048
#define AQ_ATSPI_MAX_MESSAGES 32

typedef struct AqA11yAtSpi AqA11yAtSpi;

typedef struct {
    char path[AQ_ATSPI_MAX_PATH];
    char name[AQ_ATSPI_MAX_STRING];
    char app_id[AQ_ATSPI_MAX_STRING];
    uint32_t role;
    bool has_name;
    bool has_app_id;
    bool has_extents;
    int32_t x;
    int32_t y;
    int32_t width;
    int32_t height;
} AqA11yAtSpiCandidate;

typedef struct {
    char bus_name[AQ_ATSPI_MAX_BUS_NAME];
    char root_path[AQ_ATSPI_MAX_PATH];
    char app_id[AQ_ATSPI_MAX_STRING];
    int32_t pid;
    bool has_pid;
    bool has_app_id;
    bool complete;
    AqA11yAtSpiCandidate candidates[AQ_ATSPI_MAX_CANDIDATES_PER_APP];
    size_t candidate_count;
} AqA11yAtSpiApplication;

typedef struct {
    AqA11yAtSpiApplication apps[AQ_ATSPI_MAX_APPS];
    size_t app_count;
    bool complete;
} AqA11yAtSpiSnapshot;

typedef struct {
    void *user;
    void (*snapshot)(void *user, const AqA11yAtSpiSnapshot *snapshot);
    void (*disconnected)(void *user);
} AqA11yAtSpiCallbacks;

/* Both addresses are explicit. No NULL address ever opens the user bus. */
AqA11yAtSpi *aq_a11y_atspi_create(const char *session_address,
        const char *atspi_address, const AqA11yAtSpiCallbacks *callbacks);
void aq_a11y_atspi_destroy(AqA11yAtSpi *atspi);
int aq_a11y_atspi_start(AqA11yAtSpi *atspi);
void aq_a11y_atspi_refresh(AqA11yAtSpi *atspi);

/* Process at most 32 messages and advance at most one asynchronous call. */
int aq_a11y_atspi_process(AqA11yAtSpi *atspi);
int aq_a11y_atspi_get_fd(AqA11yAtSpi *atspi);
/* Returns AQ_ATSPI_FD_READ/WRITE bits. */
int aq_a11y_atspi_get_events(AqA11yAtSpi *atspi);
/* Returns 1 and a relative millisecond delay, or 0 when no timer is needed. */
int aq_a11y_atspi_timeout_ms(AqA11yAtSpi *atspi, int *timeout_ms);
bool aq_a11y_atspi_connected(AqA11yAtSpi *atspi);

#define AQ_ATSPI_FD_READ 1
#define AQ_ATSPI_FD_WRITE 2

#ifdef __cplusplus
}
#endif
#endif
