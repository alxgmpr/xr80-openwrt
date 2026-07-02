/* Tiny one-shot i2c byte-register poke tool for mapping the PCAL6524 front-panel LED expander (0x21)
 * on the XR80 without a kernel driver / dtb node. Usage:
 *   i2cpoke <buspath> <addr_hex> op [op ...]
 *   op = wRR:VV  -> write_byte_data(reg RR = val VV)   (hex)
 *        rRR     -> read_byte_data(reg RR), prints "RR=VV"
 * e.g. i2cpoke /dev/i2c-0 21 r0c r0d r0e   ; i2cpoke /dev/i2c-0 21 w05:80 w0d:7f
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/ioctl.h>
#define I2C_SLAVE 0x0703
#define I2C_SMBUS 0x0720
#define SMBUS_READ 1
#define SMBUS_WRITE 0
#define SMBUS_BYTE_DATA 2
union smdata { uint8_t byte; uint16_t word; uint8_t block[34]; };
struct smioc { uint8_t read_write; uint8_t command; uint32_t size; union smdata *data; };
int main(int argc, char**argv){
	if(argc<4){ fprintf(stderr,"usage: %s buspath addrhex op...\n",argv[0]); return 2; }
	int fd=open(argv[1],O_RDWR); if(fd<0){ perror("open"); return 1; }
	int addr=(int)strtol(argv[2],0,16);
	if(ioctl(fd,I2C_SLAVE,addr)<0){ perror("I2C_SLAVE"); return 1; }
	for(int i=3;i<argc;i++){
		char*s=argv[i]; unsigned reg=0,val=0; union smdata d;
		if(s[0]=='w' && sscanf(s+1,"%x:%x",&reg,&val)==2){
			d.byte=val; struct smioc a={SMBUS_WRITE,reg,SMBUS_BYTE_DATA,&d};
			int r=ioctl(fd,I2C_SMBUS,&a); printf("W %02x<=%02x ret=%d\n",reg,val,r);
		} else if(s[0]=='r' && sscanf(s+1,"%x",&reg)==1){
			struct smioc a={SMBUS_READ,reg,SMBUS_BYTE_DATA,&d};
			int r=ioctl(fd,I2C_SMBUS,&a); printf("R %02x=%02x ret=%d\n",reg,r>=0?d.byte:0,r);
		} else printf("? %s\n",s);
	}
	close(fd); return 0;
}
