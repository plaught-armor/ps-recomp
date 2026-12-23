// C++'s allocation for SDL's one C++ file (hid.cpp), so it needs no libc++.
#include <stdlib.h>

void *operator new(size_t n) {
	void *p = malloc(n ? n : 1);
	if (!p) abort();
	return p;
}
void *operator new[](size_t n) { return operator new(n); }
void operator delete(void *p) noexcept { free(p); }
void operator delete[](void *p) noexcept { free(p); }
void operator delete(void *p, size_t) noexcept { free(p); }
void operator delete[](void *p, size_t) noexcept { free(p); }
