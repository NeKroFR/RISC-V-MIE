/* FreeRTOS configuration for freertos_demo on RISC-V-MIE (one hart, machine mode). */
#ifndef FREERTOS_CONFIG_H
#define FREERTOS_CONFIG_H

/* CLINT (src/rtl/clint.sv): mtime counts every clock. */
#define configMTIME_BASE_ADDRESS                ( 0x0200BFF8UL )
#define configMTIMECMP_BASE_ADDRESS             ( 0x02004000UL )
#define configCPU_CLOCK_HZ                      ( 2000000UL )      /* mtime ticks per second */
#define configTICK_RATE_HZ                      ( ( TickType_t ) 1000 ) /* a tick every 2000 cycles */
#define configISR_STACK_SIZE_WORDS              ( 256 )

#define configUSE_PREEMPTION                    1
#define configUSE_TIME_SLICING                  1
#define configUSE_PORT_OPTIMISED_TASK_SELECTION 0
#define configUSE_IDLE_HOOK                     0
#define configUSE_TICK_HOOK                     0
#define configMAX_PRIORITIES                    5
#define configMINIMAL_STACK_SIZE                ( ( unsigned short ) 256 )
#define configMAX_TASK_NAME_LEN                 8
#define configTICK_TYPE_WIDTH_IN_BITS           TICK_TYPE_WIDTH_32_BITS
#define configIDLE_SHOULD_YIELD                 1
#define configUSE_MUTEXES                       0
#define configUSE_COUNTING_SEMAPHORES           0
#define configQUEUE_REGISTRY_SIZE               0
#define configUSE_TIMERS                        0
#define configCHECK_FOR_STACK_OVERFLOW          0
#define configSUPPORT_STATIC_ALLOCATION         1
#define configSUPPORT_DYNAMIC_ALLOCATION        0

#define INCLUDE_vTaskDelete                     1
#define INCLUDE_vTaskDelay                      1
#define INCLUDE_vTaskSuspend                    1
#define INCLUDE_xTaskGetCurrentTaskHandle       1

void vAssertCalled( unsigned long line );
#define configASSERT( x )    if( ( x ) == 0 ) vAssertCalled( __LINE__ )

#endif /* FREERTOS_CONFIG_H */
