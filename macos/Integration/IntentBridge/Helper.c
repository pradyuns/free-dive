// Each argv[0] alias selects one behavior. No external programs or descendants.
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

// Record every launch and request, including any accidental retries.
static int pilot(const char *path, const char *mode) {
    char logPath[4096], gate[4096];
    snprintf(logPath, sizeof logPath, "%s.log", path);
    snprintf(gate, sizeof gate, "%s.go", path);
    FILE *log = fopen(logPath, "a+");
    if (!log) return 1;
    rewind(log);
    char line[8192];
    int generation = 1;
    while (fgets(line, sizeof line, log)) if (line[0] == '#') ++generation;
    fseek(log, 0, SEEK_END);
    fprintf(log, "#%d\n", getpid());
    fflush(log);
    const int startup = !strncmp(mode, "startup-", 8);
    if (generation == 1 && startup) {
        if (!strcmp(mode, "startup-exit")) return 1;
        if (!strcmp(mode, "startup-invalid")) { printf("review\n"); for (;;) pause(); }
        if (!strcmp(mode, "startup-timeout")) { for (;;) pause(); }
        if (!strcmp(mode, "startup-gated") || !strcmp(mode, "startup-close"))
            while (access(gate, F_OK)) usleep(1000);
    } else if (generation == 2 && !startup) {
        if (!strcmp(mode, "pilot-retry")) return 1;
        while (access(gate, F_OK)) usleep(1000);
    }
    printf("ready\n");
    while (fgets(line, sizeof line, stdin)) {
        fputs(line, log);
        fflush(log);
        if (generation == 1 && !startup) {
            if (!strcmp(mode, "pilot-timeout")) { usleep(400000); printf("review\n"); }
            if (!strcmp(mode, "pilot-reset")) {
                close(STDIN_FILENO);
                printf("hold\n");
                for (;;) pause();
            }
            return 1;
        }
        if (strcmp(line, "new-target\n")) printf("prepare\n");
    }
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 1) return 1;
    const char *mode = strrchr(argv[0], '/') + 1;
    signal(SIGTERM, SIG_IGN);
    alarm(5);
    setbuf(stdout, NULL);
    char handshake[32];
    if (!fgets(handshake, sizeof handshake, stdin) || strcmp(handshake, "pilot-v1\n")) return 1;
    if (!strncmp(mode, "pilot-", 6) || !strncmp(mode, "startup-", 8)) return pilot(argv[0], mode);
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
