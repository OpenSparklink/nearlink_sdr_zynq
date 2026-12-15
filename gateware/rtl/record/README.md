# 接收记录与回执

E310 接收记录沿[接收队列](../phy/rx_queue/sle_phy_rx_frame_queue.v)进入 [Transport](../control/transport/sle_io_transport.v)。[驱动](../../../platforms/e310/linux/pl_io-driver/README.md)通过 HP1 收集 CQ 和关联数据。
