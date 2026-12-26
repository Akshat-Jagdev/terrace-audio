int terraceTone(unsigned int master, unsigned int follower, int (*poll)(int), const float *click,int length,const float *outside,int outsideLength);
int fireProbe(int trim);
void beginTest(float level,int outdoor);
void keepStream(int trim);
void setChannels(int mode); // 0 full mix on both, 1 A left and B right, 2 B left and A right
void setMixLevels(float first,float second);
void updateFilters(double bass,double mid,double high,const double *cuts,double difference);
unsigned long long signalFrames(unsigned int side);
unsigned long long renderedFrames(void);
int currentDelay(void);
int filterVersion(void);
