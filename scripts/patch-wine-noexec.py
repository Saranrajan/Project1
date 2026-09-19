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
repl1 = "removable = TRUE;\n    fstat( fd, &st );\n    header_size = min( image_info->header_size, st.st_size );"

target2 = "return mprotect( base, size, unix_prot );"
repl2 = """if (mprotect( base, size, unix_prot ) == 0) return 0;
    if ((errno == EACCES || errno == EPERM) && (unix_prot & PROT_EXEC))
    {
        void *tmp_buf = mmap( NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0 );
        if (tmp_buf != MAP_FAILED)
        {
            memcpy( tmp_buf, base, size );
            void *anon_ptr = mmap( base, size, PROT_READ | PROT_WRITE,
                                   MAP_FIXED | MAP_PRIVATE | MAP_ANONYMOUS, -1, 0 );
            if (anon_ptr != MAP_FAILED)
            {
                memcpy( anon_ptr, tmp_buf, size );
                munmap( tmp_buf, size );
                if (mprotect( anon_ptr, size, unix_prot ) == 0)
                    return 0;
            }
            else
            {
                munmap( tmp_buf, size );
            }
        }
    }
    return -1;"""

patched_count = 0

for file_path in wine_dir.rglob("unix/virtual.c"):
    try:
        content = file_path.read_text(encoding="utf-8")
    except Exception as e:
        print(f"[patch-wine-noexec] Failed to read {file_path}: {e}")
        continue

    print(f"[patch-wine-noexec] Inspecting {file_path}")

    modified = False
    if "removable = TRUE;" in content:
        print(f"[patch-wine-noexec] removable=TRUE already present in {file_path}")
    elif target1 in content:
        content = content.replace(target1, repl1, 1)
        modified = True
        print(f"[patch-wine-noexec] Successfully patched map_image_into_view (removable=TRUE) in {file_path}")
    else:
        print(f"[patch-wine-noexec] WARNING: target1 not found in {file_path}")

    if "if (mprotect( base, size, unix_prot ) == 0) return 0;" in content:
        print(f"[patch-wine-noexec] mprotect_exec fallback already present in {file_path}")
    elif target2 in content:
        content = content.replace(target2, repl2, 1)
        modified = True
        print(f"[patch-wine-noexec] Successfully patched mprotect_exec fallback in {file_path}")
    else:
        print(f"[patch-wine-noexec] WARNING: target2 not found in {file_path}")

    if modified:
        file_path.write_text(content, encoding="utf-8")
        patched_count += 1
        print(f"[patch-wine-noexec] Saved patched {file_path}")
    elif "removable = TRUE;" in content:
        patched_count += 1

print(f"[patch-wine-noexec] Total files successfully verified/patched: {patched_count}")
if patched_count == 0:
    print("[patch-wine-noexec] ERROR: Failed to patch unix/virtual.c!", file=sys.stderr)
    sys.exit(1)
