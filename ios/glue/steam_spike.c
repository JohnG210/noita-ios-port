// Opt-in SteamKit2 feasibility hook (build with STEAMKIT=1, launch with NOITA_STEAM_SPIKE=1): runs the NativeAOT
// library's anonymous Steam logon on a background thread and logs the result. No account is used.
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>

extern int noitasteam_spike(void);  // libnoitasteam.a (C#/SteamKit2, NativeAOT)

static void *run(void *arg) {
    (void)arg;
    fprintf(stderr, "[steam-spike] starting anonymous logon\n");
    int r = noitasteam_spike();
    fprintf(stderr, "[steam-spike] result %d (1 = OK)\n", r);
    return NULL;
}

void ios_steam_spike(void) {
    if (!getenv("NOITA_STEAM_SPIKE")) return;
    pthread_t t;
    pthread_attr_t a;
    pthread_attr_init(&a);
    pthread_attr_setstacksize(&a, 8 << 20);
    pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
    pthread_create(&t, &a, run, NULL);
}
