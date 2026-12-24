#ifndef ELSEWHERE_CORE_H
#define ELSEWHERE_CORE_H

#include <stdint.h>

// Every function that returns char* returns a JSON object the caller must pass
// to ew_free: {"ok":true,"data":{...}} or {"ok":false,"code":"...","error":"..."}.
// All of them block, so call them off the main thread.

typedef void (*ew_event_callback)(void *context, const char *json);

void ew_free(char *json);

// Tunnel to this iPhone. ports_json is a JSON array of ports to try in order.
char *ew_session_open(const char *pairing_path, const char *address, const char *ports_json);
char *ew_session_close(void);

// Developer image, needed once after every reboot.
char *ew_image_mount(const char *directory);

// Location simulation. It lasts for as long as the session is open.
char *ew_location_set(double latitude, double longitude);
char *ew_location_clear(void);
char *ew_location_status(void);

// Pairing started from Settings, iOS 27 and later.
char *ew_pair_begin(const char *host_name);
char *ew_pair_wait(const char *output_path);
void ew_pair_cancel(void);

// Provisioning profile of the running app.
char *ew_profile_info(const char *profile_path);
char *ew_profile_installed(const char *profile_path, const char *executable_path);
char *ew_profile_refresh(const char *request_json, ew_event_callback callback, void *context);
char *ew_two_factor_answer(const char *answer_json);

#endif
