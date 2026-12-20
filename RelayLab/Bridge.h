#include <stdbool.h>
char * _Nonnull rl_start(const char * _Nonnull host, const char * _Nonnull ip, const char * _Nonnull token, bool raw);
void rl_stop(void);
bool rl_running(void);
char * _Nonnull rl_events(void);
void rl_free(char * _Nonnull result);
