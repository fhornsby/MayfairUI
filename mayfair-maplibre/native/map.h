#ifndef MAYFAIR_MAPLIBRE_H
#define MAYFAIR_MAPLIBRE_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#define MF_MAP_API __attribute__((visibility("default")))
#else
#define MF_MAP_API
#endif

typedef struct MFMap MFMap;
typedef void (*MFMapNotify)(void *);

typedef struct {
    double latitude, longitude, zoom, bearing, pitch;
} MFMapCamera;

typedef struct {
    const uint32_t *pixels;
    unsigned width, height;
    MFMapCamera camera;
    const char *error;
    const char *attribution;
    bool loading;
} MFMapSnapshot;

MF_MAP_API MFMap *mf_map_create(MFMapNotify, void *, MFMapCamera);
MF_MAP_API void mf_map_destroy(MFMap *);
MF_MAP_API void mf_map_resize(MFMap *, unsigned width, unsigned height, float scale);
MF_MAP_API void mf_map_style(MFMap *, const char *style, bool json);
MF_MAP_API void mf_map_camera(MFMap *, MFMapCamera);
MF_MAP_API void mf_map_pan(MFMap *, double dx, double dy);
MF_MAP_API void mf_map_zoom(MFMap *, double levels, double x, double y);
MF_MAP_API MFMapSnapshot *mf_map_take(MFMap *);
MF_MAP_API void mf_map_release(MFMapSnapshot *);

#undef MF_MAP_API
#ifdef __cplusplus
}
#endif
#endif
