// SideBot stub for P-10 (guest screenshots). Not used by this build.
#ifndef SIDEBOT_GUEST_SHOT_H
#define SIDEBOT_GUEST_SHOT_H

void osw_shot_schedule(const char *dir, double delaySeconds);
void osw_shot_listen(const char *dir, const char *runId);
void osw_shot_now(const char *token);

#endif
