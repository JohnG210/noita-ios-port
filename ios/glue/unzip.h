// Zip reader (see unzip.c): unpacks zipPath into destDir (made if missing). Returns 0, or an errno-style negative.
#ifndef NOITA_UNZIP_H
#define NOITA_UNZIP_H
int port17_unzip(const char *zipPath, const char *destDir);
// Progress of the running unzip: entries written so far and entries in the zip (0/0 before the first entry).
void port17_install_progress(long long *done, long long *total);
#endif
