/* XR80 MCU keepalive v2 — faithful replication of what stock mcumgr does to the STM32 supervisor.
 *
 * Derived from a live LD_PRELOAD trace of stock mcumgr (build/stock_trace_v2.log): it does the ~40
 * startup config writes ONCE, then polls the ADC forever — for 7 channels, every ~8s, it does
 * {write byte 0x07=<chan>; read word 0x08}. My earlier replays did the startup writes but then went
 * SILENT (or polled the wrong registers / never read 0x08), and the box reset at ~290s. Hypothesis:
 * the ongoing 8s ADC poll (specifically the read of 0x08) is the liveness signal the supervisor wants.
 *
 * This program: run startup handshake once, then loop the exact 7-channel poll every 8s. Run as a
 * daemon at boot (procd respawn). If this holds the box past ~400s, the ADC poll IS the keepalive.
 */
#include <stdint.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/ioctl.h>
#define I2C_SLAVE 0x0703
#define I2C_SMBUS 0x0720
#define SMBUS_READ 1
#define SMBUS_WRITE 0
#define SMBUS_BYTE_DATA 2
#define SMBUS_WORD_DATA 3
union smdata { uint8_t byte; uint16_t word; uint8_t block[34]; };
struct smioc { uint8_t read_write; uint8_t command; uint32_t size; union smdata *data; };
static int sm(int fd, uint8_t rw, uint8_t reg, uint32_t size, uint16_t val){
	union smdata d; d.word = val;
	struct smioc a = { rw, reg, size, &d };
	int r = ioctl(fd, I2C_SMBUS, &a);
	return r;
}
static void w(int fd, uint8_t reg, uint32_t size, uint16_t val){ sm(fd, SMBUS_WRITE, reg, size, val); usleep(2000); }
static void rd(int fd, uint8_t reg, uint32_t size){ sm(fd, SMBUS_READ, reg, size, 0); usleep(2000); }

/* startup config writes — exact order stock mcumgr issues (writes only; the interspersed
 * read-modify of 0x0a is reproduced as read-then-write here for fidelity). */
static void startup(int fd){
	w(fd,0x05,2,0x02); w(fd,0x06,2,0x01); w(fd,0x05,2,0x01); w(fd,0x06,2,0x00); w(fd,0x05,2,0x03); w(fd,0x06,2,0x00);
	w(fd,0x07,2,0x05); w(fd,0x27,3,0x0032); w(fd,0x07,2,0x02); w(fd,0x27,3,0x012c); w(fd,0x07,2,0x03); w(fd,0x27,3,0x012c);
	w(fd,0x07,2,0x01); w(fd,0x27,3,0x012c); w(fd,0x07,2,0x06); w(fd,0x27,3,0x012c);
	w(fd,0x05,2,0x00); w(fd,0x21,2,0x01); w(fd,0x05,2,0x0c); w(fd,0x21,2,0x01); w(fd,0x05,2,0x01); w(fd,0x21,2,0x01); w(fd,0x05,2,0x03); w(fd,0x21,2,0x01);
	w(fd,0x0d,3,0x8003); rd(fd,0x0a,2); w(fd,0x0a,2,0x0013);
	w(fd,0x1e,3,0x801e); rd(fd,0x0a,2); w(fd,0x0a,2,0x0013); rd(fd,0x0a,2); w(fd,0x0a,2,0x0013);
	w(fd,0x11,3,0x001e); w(fd,0x0f,3,0x2328); w(fd,0x13,3,0x2904); rd(fd,0x0a,2); w(fd,0x0a,2,0x0013);
	w(fd,0x19,2,0x0000); w(fd,0x1a,3,0x0000); w(fd,0x1c,3,0x0005); w(fd,0x26,2,0x0001); rd(fd,0x0a,2); w(fd,0x0a,2,0x0013);
	w(fd,0x2b,2,0x0000);
}
/* the 7-channel ADC poll stock runs every ~8s: for each chan, write 0x07=chan then read word 0x08 */
static const uint8_t CH[7] = {0x00,0x04,0x05,0x02,0x03,0x01,0x06};
int main(void){
	int fd = -1;
	for(;;){ fd = open("/dev/i2c-0", O_RDWR);
		if(fd>=0 && ioctl(fd, I2C_SLAVE, 0x42)>=0) break;
		if(fd>=0){ close(fd); fd=-1; } sleep(1); }
	startup(fd);
	for(;;){
		for(int i=0;i<7;i++){ w(fd,0x07,2,CH[i]); rd(fd,0x08,3); }
		sleep(8);
	}
	return 0;
}
