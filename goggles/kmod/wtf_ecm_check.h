/*
 * WTFView: DJI's kernel has its own struct net_device / struct eth_dev layouts, so
 * the module computes netdev_priv() with DJI's offset (see build.sh). Before the
 * function is used, check that the pointer really is the kernel's struct eth_dev:
 *   +0x04 spinlock debug magic (CONFIG_DEBUG_SPINLOCK), +0x14 net, +0x18 gadget.
 * On any mismatch refuse to bind instead of crashing the goggles later.
 */
static int wtf_check_eth_dev(struct net_device *net, struct usb_gadget *gadget)
{
	u32 *p = netdev_priv(net);

	if (p[1] != 0xdead4ead || (void *)p[5] != (void *)net || (void *)p[6] != (void *)gadget) {
		pr_err("usb_f_ecm(WTFView): eth_dev layout mismatch: magic %08x net %08x/%p gadget %08x/%p, not binding\n",
		       p[1], p[5], net, p[6], gadget);
		return -EINVAL;
	}
	pr_info("usb_f_ecm(WTFView): eth_dev layout OK\n");
	return 0;
}
