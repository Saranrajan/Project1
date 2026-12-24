#!/usr/bin/env python3
"""Patch Wine's dlls/ntdll/unix/virtual.c to handle Android noexec filesystem on PE sections.

1. Forces removable = TRUE in map_image_into_view so Wine maps PE sections into anonymous
   memory via pread() rather than file-backed mmap(). This prevents Android kernel EACCES/EPERM
   when applying PROT_EXEC to sections.
2. In mprotect_exec(), provides an anonymous memory remapping fallback if mprotect fails
   with EACCES or EPERM on PROT_EXEC mappings.
"""
import pathlib
import sys

wine_dir = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "third_party/hangover/wine").resolve()
print(f"[patch-wine-noexec] Search directory: {wine_dir}")

if not wine_dir.is_dir():
    print(f"Error: {wine_dir} is not a directory", file=sys.stderr)
    sys.exit(1)

target1 = "fstat( fd, &st );\n    header_size = min( image_info->header_size, st.st_size );"
marker1 = "removable = TRUE; /* project1-android-noexec */"
repl1 = f"{marker1}\n    fstat( fd, &st );\n    header_size = min( image_info->header_size, st.st_size );"

target2 = "return mprotect( base, size, unix_prot );"
marker2 = "/* project1-android-mprotect-fallback */"
repl2 = f"""{marker2}
    if (mprotect( base, size, unix_prot ) == 0) return 0;
    if ((errno == EACCES || errno == EPERM) && (unix_prot & PROT_EXEC) && size)
    {{
        int saved_errno = errno;
        void *tmp_buf = mmap( NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0 );
        if (tmp_buf != MAP_FAILED)
        {{
            if (mprotect( base, size, PROT_READ ) == 0)
            {{
                memcpy( tmp_buf, base, size );
                void *anon_ptr = mmap( base, size, PROT_READ | PROT_WRITE,
                                       MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0 );
                if (anon_ptr != MAP_FAILED)
                {{
                    memcpy( anon_ptr, tmp_buf, size );
                    munmap( tmp_buf, size );
#ifdef HAVE___CLEAR_CACHE
                    __clear_cache( (char *)anon_ptr, (char *)anon_ptr + size );
#endif
                    if (mprotect( anon_ptr, size, unix_prot ) == 0)
                        return 0;
                    return -1;
                }}
            }}
            munmap( tmp_buf, size );
        }}
        errno = saved_errno;
    }}
    return -1;"""

patched_count = 0
candidates = list(wine_dir.rglob("unix/virtual.c"))
if not candidates:
    print("[patch-wine-noexec] ERROR: No unix/virtual.c found!", file=sys.stderr)
    sys.exit(1)

for file_path in candidates:
    content = file_path.read_text(encoding="utf-8")
    print(f"[patch-wine-noexec] Inspecting {file_path}")

    modified = False
    has_patch1 = marker1 in content
    if has_patch1:
        print(f"[patch-wine-noexec] map_image_into_view patch already present in {file_path}")
    elif content.count(target1) == 1:
        content = content.replace(target1, repl1, 1)
        modified = True
        has_patch1 = True
        print(f"[patch-wine-noexec] Patched map_image_into_view (removable=TRUE) in {file_path}")
    else:
        print(
            f"[patch-wine-noexec] ERROR: Expected exactly 1 match for target1 in {file_path}, "
            f"found {content.count(target1)}",
            file=sys.stderr,
        )

    has_patch2 = marker2 in content
    if has_patch2:
        print(f"[patch-wine-noexec] mprotect_exec fallback already present in {file_path}")
    elif content.count(target2) == 1:
        content = content.replace(target2, repl2, 1)
        modified = True
        has_patch2 = True
        print(f"[patch-wine-noexec] Patched mprotect_exec anonymous fallback in {file_path}")
    else:
        print(
            f"[patch-wine-noexec] ERROR: Expected exactly 1 match for target2 in {file_path}, "
            f"found {content.count(target2)}",
            file=sys.stderr,
        )

    if not (has_patch1 and has_patch2):
        print(f"[patch-wine-noexec] ERROR: Incomplete patch in {file_path}!", file=sys.stderr)
        sys.exit(1)

    if modified:
        file_path.write_text(content, encoding="utf-8")
        print(f"[patch-wine-noexec] Saved patched {file_path}")
    patched_count += 1

print(f"[patch-wine-noexec] Total files verified/patched: {patched_count}")
if patched_count == 0:
    print("[patch-wine-noexec] ERROR: Failed to patch unix/virtual.c!", file=sys.stderr)
    sys.exit(1)
