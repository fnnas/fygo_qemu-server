#include <stdio.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>
#include "trim_machine.h"
#include "trim_dev.h"
int main(void) {
    setbuf(stdout,NULL);
    trim_machine_init();
    struct trim_dev *dev=trim_dev_get();
    if (!dev) return 1;
    printf("probe %s\n",dev->name);
    printf("fan %d %d temp %d reset %d\n",trim_fan_speed_get(TRIM_FAN_CPU,0),trim_fan_speed_get(TRIM_FAN_SYS,0),trim_baseboard_temperature(),trim_reset_press_seconds());
    printf("buttons %d %d %d\n", trim_reset_press_seconds(), trim_power_press_seconds(),
           trim_reboot_button_get());
    for(int i=0;i<=1;i++) {
        int ret=trim_boot_on_power_set(i);
        printf("power %d %d %d\n",i,ret,trim_boot_on_power_get());
        getchar();
    }
    struct rtc_wakeup_time rtc={22,12,34,56,1}, out={0};
    int ret=trim_next_boot_time_set(&rtc);
    int get=trim_next_boot_time_get(&out);
    printf("rtc %d %d %d %d %d %d\n",ret,get,out.day,out.hour,out.minute,out.second);
    int beep=trim_beep(1100);
    usleep(40000);
    trim_beep_stop();
    printf("beep %d\n", beep);
    for (int i = 0; i < 2; i++) {
        trim_fan_t fan = i ? TRIM_FAN_SYS : TRIM_FAN_CPU;
        /* Curve-only controllers use software PWM, with no hardware gear table. */
        int curve = i ? dev->sys_curve && !dev->nr_sys_fan_ctrl
                      : dev->cpu_curve && !dev->nr_fan_ctrl;
        if (curve) {
            int set = trim_fan_pwm_manual_ctrl(fan, 0, 1);
            printf("manual %d %d %d\n", i, set, trim_fan_pwm_manual_get(fan, 0));
        }
        int result = trim_fan_gear_set(fan, 0, 1);
        int gear = trim_fan_gear_get(fan, 0);
        int pwm = trim_fan_pwm_set(fan, 0, 50);
        printf("control %d %d %d %d %d\n", i, result, gear, pwm, trim_fan_speed_get(fan, 0));
    }
    struct trim_led_ctrl *led = NULL;
    int count = trim_led_get_all(&led);
    for (int j = 0; j < count; j++) {
        if (led[j].type == TRIM_POWER_LED && led[j].light == LED_LIGHT_WHITE &&
            strcmp(dev->name, "Minix") != 0)
            led[j].light = LED_LIGHT_BLUE;
        for (int on = 1; on >= 0; on--) {
            led[j].on_msec = on ? -1 : 0;
            led[j].off_msec = on ? 0 : -1;
            int rc = trim_machine_led_control(&led[j]);
            printf("LED %d %d %d %d %d\n", led[j].type, led[j].index, led[j].light, on, rc);
            getchar();
        }
    }
    free(led);
    return 0;
}
