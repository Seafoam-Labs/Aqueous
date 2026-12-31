// SPDX-FileCopyrightText: © 2026 Seafoam Labs
// SPDX-License-Identifier: GPL-3.0-only

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#include <X11/Xcursor/Xcursor.h>

/*
 * Deterministic cursor for RGB-inversion tests. The quadrants distinguish
 * opaque primary colors, a partially transparent premultiplied primary, and a
 * fully transparent region that must leave the desktop untouched.
 */
enum { size = 24 };

static uint32_t pixel_at(unsigned int x, unsigned int y) {
	if (x < size / 2 && y < size / 2) return UINT32_C(0xFFFF0000); /* opaque red */
	if (x >= size / 2 && y < size / 2) return UINT32_C(0xFF00FF00); /* opaque green */
	if (x < size / 2 && y >= size / 2) return UINT32_C(0xFF0000FF); /* opaque blue */
	if (x < size * 3 / 4) return UINT32_C(0x80800000); /* 50% premultiplied red */
	return UINT32_C(0x00000000); /* transparent */
}

int main(int argc, char **argv) {
	if (argc != 2) {
		fprintf(stderr, "usage: %s OUTPUT\n", argv[0]);
		return EXIT_FAILURE;
	}

	XcursorImage *image = XcursorImageCreate(size, size);
	if (image == NULL) {
		fprintf(stderr, "failed to allocate %dx%d XCursor image\n", size, size);
		return EXIT_FAILURE;
	}

	image->size = size;
	image->xhot = 0;
	image->yhot = 0;
	image->delay = 0;
	for (unsigned int y = 0; y < size; y++) {
		for (unsigned int x = 0; x < size; x++) {
			image->pixels[y * size + x] = pixel_at(x, y);
		}
	}

	XcursorImages *images = XcursorImagesCreate(1);
	if (images == NULL) {
		fprintf(stderr, "failed to allocate XCursor image set\n");
		XcursorImageDestroy(image);
		return EXIT_FAILURE;
	}
	images->images[images->nimage++] = image;

	const XcursorBool saved = XcursorFilenameSaveImages(argv[1], images);
	XcursorImagesDestroy(images);
	if (!saved) {
		fprintf(stderr, "failed to write XCursor theme to %s\n", argv[1]);
		return EXIT_FAILURE;
	}
	return EXIT_SUCCESS;
}
