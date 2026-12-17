#ifndef DESKTOPHUB_ARCHIVE_BRIDGE_H
#define DESKTOPHUB_ARCHIVE_BRIDGE_H
#include <sys/types.h>
#include <stdint.h>
/* Public libarchive C ABI; implementation is supplied by macOS libarchive. */
struct archive;
struct archive_entry;
struct archive *archive_read_new(void);
int archive_read_support_filter_all(struct archive *);
/* Formats are registered one by one instead of with archive_read_support_format_all():
   the wildcard also enables the mtree reader, which claims plain text and breaks
   single-file compressed streams. Only the formats below exist in the system library. */
int archive_read_support_format_zip(struct archive *);
int archive_read_support_format_7zip(struct archive *);
int archive_read_support_format_rar(struct archive *);
int archive_read_support_format_rar5(struct archive *);
int archive_read_support_format_tar(struct archive *);
int archive_read_support_format_cpio(struct archive *);
int archive_read_support_format_iso9660(struct archive *);
int archive_read_support_format_xar(struct archive *);
int archive_read_support_format_cab(struct archive *);
int archive_read_support_format_lha(struct archive *);
int archive_read_support_format_ar(struct archive *);
int archive_read_support_format_warc(struct archive *);
int archive_read_support_format_empty(struct archive *);
int archive_read_support_format_raw(struct archive *);
int archive_read_add_passphrase(struct archive *, const char *);
int archive_read_open_filename(struct archive *, const char *, size_t);
int archive_read_next_header(struct archive *, struct archive_entry **);
ssize_t archive_read_data(struct archive *, void *, size_t);
int archive_read_data_skip(struct archive *);
int archive_read_free(struct archive *);
const char *archive_error_string(struct archive *);
const char *archive_format_name(struct archive *);
int archive_filter_code(struct archive *, int);
const char *archive_entry_pathname(struct archive_entry *);
const char *archive_entry_symlink(struct archive_entry *);
const char *archive_entry_hardlink(struct archive_entry *);
int64_t archive_entry_size(struct archive_entry *);
mode_t archive_entry_filetype(struct archive_entry *);
#endif
