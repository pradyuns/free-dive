// Each hard link selects one behavior. No external programs or descendants.
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc != 1) return 1;
    const char *mode = strrchr(argv[0], '/') + 1;
    signal(SIGTERM, SIG_IGN);
    alarm(5);
    setbuf(stdout, NULL);
    char handshake[32];
    if (!fgets(handshake, sizeof handshake, stdin) || strcmp(handshake, "pilot-v1\n")) return 1;
    if (!strcmp(mode, "cold")) usleep(225000);
    if (!strcmp(mode, "wrong-ready")) { printf("review\n"); return 0; }
    if (!strcmp(mode, "no-ready")) { for (;;) pause(); }
    printf("ready\n");
    char marker[4096];
    snprintf(marker, sizeof marker, "%s.ready", argv[0]);
    FILE *ready = fopen(marker, "w");
    if (!ready) return 1;
    fprintf(ready, "%d", getpid());
    fclose(ready);
    char line[8192];
    if (!fgets(line, sizeof line, stdin)) return 1;
    if (!strcmp(mode, "exit")) return 1;
    if (!strcmp(mode, "partial")) { printf("review"); return 0; }
    if (!strcmp(mode, "invalid")) printf("\xff\n");
    if (!strcmp(mode, "unknown")) printf("approve\n");
    if (!strcmp(mode, "extra")) printf("hold\nhold\n");
    if (!strcmp(mode, "flood")) for (;;) printf("aaaaaaaaaaaaaaaa");
    if (!strcmp(mode, "late")) { usleep(200000); printf("review\n"); }
    if (!strcmp(mode, "slow")) {
        for (const char *p = "review\n"; *p; ++p) { putchar(*p); usleep(40000); }
    }
    if (!strcmp(mode, "closed")) { close(STDIN_FILENO); printf("hold\n"); }
    if (!strcmp(mode, "blocked") || !strcmp(mode, "cold")) printf("hold\n");
    if (!strcmp(mode, "wire") && !strcmp(line, "new-target\n") &&
        fgets(line, sizeof line, stdin) && !strcmp(line, "42\tdraft new-target text\n")) {
        printf("navi");
        usleep(1000);
        printf("gate\n");
    }
    for (;;) pause();
}
