#include <linux/atomic.h>
#include <linux/blk-mq.h>
#include <linux/blkdev.h>
#include <linux/highmem.h>
#include <linux/init.h>
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/random.h>
#include <linux/spinlock.h>
#include <linux/string.h>
#include <linux/vmalloc.h>

#define DEMENTIA_NAME "dementia"
#define DEMENTIA_SECTOR_SHIFT 9
#define DEMENTIA_PPM 1000000U
#define DEMENTIA_STATUS_BYTES (1ULL << 30)

enum dementia_mode {
	DEMENTIA_NONE,
	DEMENTIA_DROP_WRITE,
	DEMENTIA_FLIP_BYTE,
	DEMENTIA_WRONG_PAGE,
	DEMENTIA_RANDOM_READ,
	DEMENTIA_ZERO_READ,
	DEMENTIA_ONES_READ,
	DEMENTIA_RANDOM_PAGE,
	DEMENTIA_TORN_WRITE,
	DEMENTIA_MISDIRECT_WRITE,
	DEMENTIA_CHAOS,
};

struct dementia_device {
	u8 *data;
	u64 size;
	u64 rng_state;
	spinlock_t lock;
	struct blk_mq_tag_set tag_set;
	struct gendisk *disk;
	int major;
	atomic64_t bytes_written;
	atomic64_t corruptions;
	atomic64_t next_status_bytes;
	u64 event_progress_bytes;
	u32 interval_jitter_ppm;
};

static struct dementia_device device;
static unsigned int size_mb = 512;
static unsigned long seed;
static char *mode = "none";
static bool verbose;
static unsigned long long trigger_after_mb;
static unsigned int event_interval_mb;
static bool event_always;
static unsigned int event_jitter_pct;
static unsigned int decay_over_mb;
static unsigned int final_interval_mb;
static enum dementia_mode selected_mode;

module_param(size_mb, uint, 0444);
MODULE_PARM_DESC(size_mb, "RAM disk size in MiB (default: 512)");
module_param(seed, ulong, 0444);
MODULE_PARM_DESC(seed, "PRNG seed; zero chooses and reports a random seed");
module_param(mode, charp, 0444);
MODULE_PARM_DESC(mode, "none, drop_write, flip_byte, wrong_page, random_read, zero_read, ones_read, random_page, torn_write, misdirect_write, or chaos");
module_param(verbose, bool, 0444);
MODULE_PARM_DESC(verbose, "log corruption events to the kernel log");
module_param(trigger_after_mb, ullong, 0444);
MODULE_PARM_DESC(trigger_after_mb, "do not corrupt until this many MiB have been written");
module_param(event_interval_mb, uint, 0444);
MODULE_PARM_DESC(event_interval_mb, "MiB of applicable I/O between corruption events; zero disables events");
module_param(event_always, bool, 0444);
MODULE_PARM_DESC(event_always, "corrupt every applicable request after the trigger");
module_param(event_jitter_pct, uint, 0444);
MODULE_PARM_DESC(event_jitter_pct, "seeded interval variation in percent (0-100)");
module_param(decay_over_mb, uint, 0444);
MODULE_PARM_DESC(decay_over_mb, "written MiB over which the event interval decays to final_interval_mb");
module_param(final_interval_mb, uint, 0444);
MODULE_PARM_DESC(final_interval_mb, "event interval after decay; zero means every applicable request");

static u64 dementia_random_locked(struct dementia_device *dev)
{
	u64 x = dev->rng_state;

	x ^= x << 13;
	x ^= x >> 7;
	x ^= x << 17;
	dev->rng_state = x;
	return x;
}

static bool dementia_mode_applies(bool write)
{
	switch (selected_mode) {
	case DEMENTIA_DROP_WRITE:
	case DEMENTIA_FLIP_BYTE:
	case DEMENTIA_RANDOM_PAGE:
	case DEMENTIA_TORN_WRITE:
	case DEMENTIA_MISDIRECT_WRITE:
		return write;
	case DEMENTIA_WRONG_PAGE:
	case DEMENTIA_RANDOM_READ:
	case DEMENTIA_ZERO_READ:
	case DEMENTIA_ONES_READ:
		return !write;
	case DEMENTIA_CHAOS:
		return true;
	case DEMENTIA_NONE:
	default:
		return false;
	}
}

static u32 dementia_effective_interval_mb(u64 written)
{
	u64 threshold = (u64)trigger_after_mb << 20;
	u64 elapsed_mb;
	u64 decrease;

	if (!event_interval_mb || event_always)
		return event_interval_mb;
	if (!decay_over_mb || written <= threshold)
		return event_interval_mb;

	elapsed_mb = (written - threshold) >> 20;
	if (elapsed_mb >= decay_over_mb)
		return final_interval_mb;

	decrease = (u64)(event_interval_mb - final_interval_mb) * elapsed_mb;
	return event_interval_mb - div_u64(decrease, decay_over_mb);
}

static u64 dementia_interval_target_bytes(u32 interval_mb, u32 jitter_ppm)
{
	u64 interval = (u64)interval_mb << 20;
	u64 whole = div_u64(interval, DEMENTIA_PPM);
	u64 remainder = interval % DEMENTIA_PPM;
	u64 target = whole * jitter_ppm +
		div_u64(remainder * jitter_ppm, DEMENTIA_PPM);

	return max_t(u64, target, 1);
}

static u32 dementia_sample_jitter_locked(struct dementia_device *dev)
{
	u32 spread;
	u32 low;

	if (!event_jitter_pct)
		return DEMENTIA_PPM;

	spread = event_jitter_pct * 10000U;
	low = DEMENTIA_PPM - spread;
	return low + dementia_random_locked(dev) % ((u64)spread * 2 + 1);
}

static bool dementia_should_corrupt(struct dementia_device *dev, size_t bytes,
				    bool write, u64 written)
{
	u64 threshold = (u64)trigger_after_mb << 20;
	u64 eligible_bytes = bytes;
	u32 interval_mb;
	u64 target;
	unsigned long flags;
	bool corrupt = false;

	if (!bytes || !dementia_mode_applies(write))
		return false;
	if (written < threshold)
		return false;
	if (!event_always && !event_interval_mb)
		return false;
	if (event_always)
		return true;
	if (write && written - bytes < threshold)
		eligible_bytes = written - threshold;

	interval_mb = dementia_effective_interval_mb(written);
	if (!interval_mb)
		return true;
	spin_lock_irqsave(&dev->lock, flags);
	if (U64_MAX - dev->event_progress_bytes < eligible_bytes)
		dev->event_progress_bytes = U64_MAX;
	else
		dev->event_progress_bytes += eligible_bytes;
	target = dementia_interval_target_bytes(interval_mb,
						dev->interval_jitter_ppm);
	if (dev->event_progress_bytes >= target) {
		dev->event_progress_bytes -= target;
		dev->interval_jitter_ppm = dementia_sample_jitter_locked(dev);
		corrupt = true;
	}
	spin_unlock_irqrestore(&dev->lock, flags);
	return corrupt;
}

static enum dementia_mode dementia_effect(struct dementia_device *dev,
					   bool write)
{
	unsigned long flags;
	u64 random;

	if (selected_mode != DEMENTIA_CHAOS)
		return selected_mode;

	spin_lock_irqsave(&dev->lock, flags);
	random = dementia_random_locked(dev);
	spin_unlock_irqrestore(&dev->lock, flags);

	if (write) {
		static const enum dementia_mode effects[] = {
			DEMENTIA_DROP_WRITE,
			DEMENTIA_FLIP_BYTE,
			DEMENTIA_RANDOM_PAGE,
			DEMENTIA_TORN_WRITE,
			DEMENTIA_MISDIRECT_WRITE,
		};
		return effects[random % ARRAY_SIZE(effects)];
	}

	{
		static const enum dementia_mode effects[] = {
			DEMENTIA_WRONG_PAGE,
			DEMENTIA_RANDOM_READ,
			DEMENTIA_ZERO_READ,
			DEMENTIA_ONES_READ,
		};

		return effects[random % ARRAY_SIZE(effects)];
	}
}

static void dementia_fill_random_locked(struct dementia_device *dev, u8 *dst,
					 size_t length)
{
	while (length) {
		u64 value = dementia_random_locked(dev);
		size_t chunk = min_t(size_t, length, sizeof(value));

		memcpy(dst, &value, chunk);
		dst += chunk;
		length -= chunk;
	}
}

static void dementia_copy_to_wrapped(struct dementia_device *dev, u64 offset,
				     const u8 *source, size_t length)
{
	size_t first = min_t(u64, length, dev->size - offset);

	memcpy(dev->data + offset, source, first);
	if (first != length)
		memcpy(dev->data, source + first, length - first);
}

static const char *dementia_mode_name(enum dementia_mode effect)
{
	static const char *const names[] = {
		[DEMENTIA_NONE] = "none",
		[DEMENTIA_DROP_WRITE] = "drop_write",
		[DEMENTIA_FLIP_BYTE] = "flip_byte",
		[DEMENTIA_WRONG_PAGE] = "wrong_page",
		[DEMENTIA_RANDOM_READ] = "random_read",
		[DEMENTIA_ZERO_READ] = "zero_read",
		[DEMENTIA_ONES_READ] = "ones_read",
		[DEMENTIA_RANDOM_PAGE] = "random_page",
		[DEMENTIA_TORN_WRITE] = "torn_write",
		[DEMENTIA_MISDIRECT_WRITE] = "misdirect_write",
		[DEMENTIA_CHAOS] = "chaos",
	};

	return names[effect];
}

static void dementia_note_write_progress(struct dementia_device *dev,
					 u64 written)
{
	u64 next = atomic64_read(&dev->next_status_bytes);
	u64 following;

	if (written < next)
		return;
	following = round_down(written, DEMENTIA_STATUS_BYTES) +
		    DEMENTIA_STATUS_BYTES;
	if (atomic64_cmpxchg(&dev->next_status_bytes, next, following) != next)
		return;

	pr_info(DEMENTIA_NAME ": progress written=%llu MiB corruptions=%lld effective_event_interval_mb=%u\n",
		written >> 20, atomic64_read(&dev->corruptions),
		dementia_effective_interval_mb(written));
}

static void dementia_log_event(enum dementia_mode effect, sector_t sector,
			       size_t bytes, u64 detail_a, u64 detail_b)
{
	s64 total = atomic64_inc_return(&device.corruptions);
	const char *name = dementia_mode_name(effect);

	if (!verbose) {
		if (total == 1 || !(total % 1000000))
			pr_info(DEMENTIA_NAME ": active mode=%s corruptions=%lld written_bytes=%lld; use verbose=1 for per-event details\n",
				name, total,
				atomic64_read(&device.bytes_written));
		return;
	}

	switch (effect) {
	case DEMENTIA_DROP_WRITE:
		pr_info(DEMENTIA_NAME ": corruption=drop_write sector=%llu bytes=%zu action=acknowledged_without_store total=%lld\n",
			(unsigned long long)sector, bytes, total);
		break;
	case DEMENTIA_FLIP_BYTE:
		pr_info(DEMENTIA_NAME ": corruption=flip_byte sector=%llu bytes=%zu byte_offset=%llu bit=%llu total=%lld\n",
			(unsigned long long)sector, bytes, detail_a, detail_b, total);
		break;
	case DEMENTIA_WRONG_PAGE:
		pr_info(DEMENTIA_NAME ": corruption=wrong_page sector=%llu bytes=%zu source_sector=%llu total=%lld\n",
			(unsigned long long)sector, bytes, detail_a, total);
		break;
	case DEMENTIA_RANDOM_READ:
		pr_info(DEMENTIA_NAME ": corruption=random_read sector=%llu generated_bytes=%zu total=%lld\n",
			(unsigned long long)sector, bytes, total);
		break;
	case DEMENTIA_ZERO_READ:
	case DEMENTIA_ONES_READ:
		pr_info(DEMENTIA_NAME ": corruption=%s sector=%llu replaced_bytes=%zu fill=0x%02llx total=%lld\n",
			name, (unsigned long long)sector, bytes, detail_a, total);
		break;
	case DEMENTIA_RANDOM_PAGE:
		pr_info(DEMENTIA_NAME ": corruption=random_page sector=%llu request_bytes=%zu page_byte_offset=%llu replaced_bytes=%llu total=%lld\n",
			(unsigned long long)sector, bytes, detail_a, detail_b, total);
		break;
	case DEMENTIA_TORN_WRITE:
		pr_info(DEMENTIA_NAME ": corruption=torn_write sector=%llu bytes=%zu kept_half=%s stored_bytes=%llu total=%lld\n",
			(unsigned long long)sector, bytes,
			detail_a ? "first" : "second", detail_b, total);
		break;
	case DEMENTIA_MISDIRECT_WRITE:
		pr_info(DEMENTIA_NAME ": corruption=misdirect_write source_sector=%llu target_sector=%llu bytes=%zu total=%lld\n",
			(unsigned long long)sector, detail_a, bytes, total);
		break;
	case DEMENTIA_NONE:
	case DEMENTIA_CHAOS:
		break;
	}
}

static blk_status_t dementia_transfer(struct dementia_device *dev,
				      struct request *request)
{
	struct req_iterator iterator;
	struct bio_vec segment;
	u64 offset = (u64)blk_rq_pos(request) << DEMENTIA_SECTOR_SHIFT;
	size_t request_bytes = blk_rq_bytes(request);
	bool write = req_op(request) == REQ_OP_WRITE;
	bool corrupt;
	enum dementia_mode effect = DEMENTIA_NONE;
	unsigned long flags;
	size_t cursor = 0;
	u64 misdirect_offset = 0;
	u64 detail_a = 0;
	u64 detail_b = 0;
	u64 written = atomic64_read(&dev->bytes_written);
	bool torn_keep_first = false;

	if (offset > dev->size || request_bytes > dev->size - offset)
		return BLK_STS_IOERR;

	if (write) {
		written = atomic64_add_return(request_bytes, &dev->bytes_written);

		dementia_note_write_progress(dev, written);
	}
	corrupt = dementia_should_corrupt(dev, request_bytes, write, written);
	if (corrupt)
		effect = dementia_effect(dev, write);
	if (effect == DEMENTIA_TORN_WRITE ||
	    effect == DEMENTIA_MISDIRECT_WRITE) {
		u64 random;

		spin_lock_irqsave(&dev->lock, flags);
		random = dementia_random_locked(dev);
		spin_unlock_irqrestore(&dev->lock, flags);
		if (effect == DEMENTIA_TORN_WRITE) {
			torn_keep_first = random & 1;
			detail_a = torn_keep_first;
			detail_b = request_bytes / 2;
		} else {
			u64 page_count = dev->size >> PAGE_SHIFT;
			u64 page_delta = 1 + random % (page_count - 1);

			misdirect_offset = (offset + page_delta * PAGE_SIZE) %
					   dev->size;
			detail_a = misdirect_offset >> DEMENTIA_SECTOR_SHIFT;
		}
	}
	if (effect == DEMENTIA_WRONG_PAGE)
		detail_a = ((offset + PAGE_SIZE) % dev->size) >>
			   DEMENTIA_SECTOR_SHIFT;
	else if (effect == DEMENTIA_ZERO_READ)
		detail_a = 0;
	else if (effect == DEMENTIA_ONES_READ)
		detail_a = 0xff;

	if (effect == DEMENTIA_DROP_WRITE) {
		dementia_log_event(effect, blk_rq_pos(request), request_bytes, 0, 0);
		return BLK_STS_OK;
	}

	rq_for_each_segment(segment, request, iterator) {
		void *mapping = kmap_local_page(segment.bv_page);
		u8 *buffer = mapping + segment.bv_offset;
		u8 *storage = dev->data + offset + cursor;

		spin_lock_irqsave(&dev->lock, flags);
		if (effect == DEMENTIA_TORN_WRITE) {
			size_t half = request_bytes / 2;

			if (torn_keep_first && cursor < half) {
				size_t length = min(segment.bv_len, half - cursor);

				memcpy(storage, buffer, length);
			} else if (!torn_keep_first && cursor + segment.bv_len > half) {
				size_t skip = cursor < half ? half - cursor : 0;

				memcpy(storage + skip, buffer + skip,
				       segment.bv_len - skip);
			}
		} else if (effect == DEMENTIA_MISDIRECT_WRITE) {
			u64 target = (misdirect_offset + cursor) % dev->size;

			dementia_copy_to_wrapped(dev, target, buffer,
						 segment.bv_len);
		} else if (write) {
			memcpy(storage, buffer, segment.bv_len);
		} else if (effect == DEMENTIA_RANDOM_READ) {
			dementia_fill_random_locked(dev, buffer, segment.bv_len);
		} else if (effect == DEMENTIA_ZERO_READ) {
			memset(buffer, 0, segment.bv_len);
		} else if (effect == DEMENTIA_ONES_READ) {
			memset(buffer, 0xff, segment.bv_len);
		} else if (effect == DEMENTIA_WRONG_PAGE) {
			u64 source = (offset + cursor + PAGE_SIZE) % dev->size;
			size_t first = min_t(size_t, segment.bv_len, dev->size - source);

			memcpy(buffer, dev->data + source, first);
			if (first != segment.bv_len)
				memcpy(buffer + first, dev->data, segment.bv_len - first);
		} else {
			memcpy(buffer, storage, segment.bv_len);
		}
		spin_unlock_irqrestore(&dev->lock, flags);
		if (!write)
			flush_dcache_page(segment.bv_page);
		kunmap_local(mapping);
		cursor += segment.bv_len;
	}

	if (effect == DEMENTIA_FLIP_BYTE && request_bytes) {
		u64 victim;
		u64 bit;

		spin_lock_irqsave(&dev->lock, flags);
		victim = offset + dementia_random_locked(dev) % request_bytes;
		bit = dementia_random_locked(dev) & 7;
		dev->data[victim] ^= 1U << bit;
		spin_unlock_irqrestore(&dev->lock, flags);
		detail_a = victim - offset;
		detail_b = bit;
	} else if (effect == DEMENTIA_RANDOM_PAGE && request_bytes) {
		u64 victim;
		u64 page_start;
		size_t length;

		spin_lock_irqsave(&dev->lock, flags);
		victim = offset + dementia_random_locked(dev) % request_bytes;
		page_start = round_down(victim, (u64)PAGE_SIZE);
		length = min_t(u64, PAGE_SIZE, dev->size - page_start);
		dementia_fill_random_locked(dev, dev->data + page_start, length);
		spin_unlock_irqrestore(&dev->lock, flags);
		detail_a = page_start;
		detail_b = length;
	}

	if (corrupt)
		dementia_log_event(effect, blk_rq_pos(request), request_bytes,
				   detail_a, detail_b);
	return BLK_STS_OK;
}

static blk_status_t dementia_queue_rq(struct blk_mq_hw_ctx *hctx,
				      const struct blk_mq_queue_data *bd)
{
	struct request *request = bd->rq;
	struct dementia_device *dev = request->q->queuedata;
	blk_status_t status;

	blk_mq_start_request(request);
	switch (req_op(request)) {
	case REQ_OP_READ:
	case REQ_OP_WRITE:
		status = dementia_transfer(dev, request);
		break;
	case REQ_OP_FLUSH:
		status = BLK_STS_OK;
		break;
	case REQ_OP_DISCARD:
	case REQ_OP_WRITE_ZEROES: {
		u64 offset = (u64)blk_rq_pos(request) << DEMENTIA_SECTOR_SHIFT;
		size_t bytes = blk_rq_bytes(request);
		unsigned long flags;

		if (offset > dev->size || bytes > dev->size - offset) {
			status = BLK_STS_IOERR;
			break;
		}
		spin_lock_irqsave(&dev->lock, flags);
		memset(dev->data + offset, 0, bytes);
		spin_unlock_irqrestore(&dev->lock, flags);
		dementia_note_write_progress(dev,
			atomic64_add_return(bytes, &dev->bytes_written));
		status = BLK_STS_OK;
		break;
	}
	default:
		status = BLK_STS_NOTSUPP;
		break;
	}
	blk_mq_end_request(request, status);
	return BLK_STS_OK;
}

static const struct blk_mq_ops dementia_mq_ops = {
	.queue_rq = dementia_queue_rq,
};

static const struct block_device_operations dementia_fops = {
	.owner = THIS_MODULE,
};

static int dementia_parse_mode(void)
{
	if (!strcmp(mode, "none"))
		selected_mode = DEMENTIA_NONE;
	else if (!strcmp(mode, "drop_write"))
		selected_mode = DEMENTIA_DROP_WRITE;
	else if (!strcmp(mode, "flip_byte"))
		selected_mode = DEMENTIA_FLIP_BYTE;
	else if (!strcmp(mode, "wrong_page"))
		selected_mode = DEMENTIA_WRONG_PAGE;
	else if (!strcmp(mode, "random_read"))
		selected_mode = DEMENTIA_RANDOM_READ;
	else if (!strcmp(mode, "zero_read"))
		selected_mode = DEMENTIA_ZERO_READ;
	else if (!strcmp(mode, "ones_read"))
		selected_mode = DEMENTIA_ONES_READ;
	else if (!strcmp(mode, "random_page"))
		selected_mode = DEMENTIA_RANDOM_PAGE;
	else if (!strcmp(mode, "torn_write"))
		selected_mode = DEMENTIA_TORN_WRITE;
	else if (!strcmp(mode, "misdirect_write"))
		selected_mode = DEMENTIA_MISDIRECT_WRITE;
	else if (!strcmp(mode, "chaos"))
		selected_mode = DEMENTIA_CHAOS;
	else
		return -EINVAL;
	return 0;
}

static int __init dementia_init(void)
{
	struct queue_limits limits = {
		.logical_block_size = 512,
		.physical_block_size = PAGE_SIZE,
		.features = BLK_FEAT_SYNCHRONOUS,
	};
	int error;

	if (!size_mb || (u64)size_mb << 20 > SIZE_MAX) {
		pr_err(DEMENTIA_NAME ": invalid size_mb=%u\n", size_mb);
		return -EINVAL;
	}
	if (event_jitter_pct > 100) {
		pr_err(DEMENTIA_NAME ": event_jitter_pct must be 0 through 100\n");
		return -EINVAL;
	}
	if (trigger_after_mb > (U64_MAX >> 20)) {
		pr_err(DEMENTIA_NAME ": trigger_after_mb is too large\n");
		return -EINVAL;
	}
	if (event_always && (event_interval_mb || event_jitter_pct ||
			     decay_over_mb || final_interval_mb)) {
		pr_err(DEMENTIA_NAME ": event_always cannot be combined with interval, jitter, or decay parameters\n");
		return -EINVAL;
	}
	if (!event_interval_mb && (event_jitter_pct || decay_over_mb ||
				   final_interval_mb)) {
		pr_err(DEMENTIA_NAME ": event_interval_mb is required for jitter or decay\n");
		return -EINVAL;
	}
	if (!decay_over_mb && final_interval_mb) {
		pr_err(DEMENTIA_NAME ": decay_over_mb is required with final_interval_mb\n");
		return -EINVAL;
	}
	if (final_interval_mb > event_interval_mb) {
		pr_err(DEMENTIA_NAME ": final_interval_mb cannot exceed event_interval_mb\n");
		return -EINVAL;
	}
	error = dementia_parse_mode();
	if (error) {
		pr_err(DEMENTIA_NAME ": unknown mode '%s'\n", mode);
		return error;
	}

	device.size = (u64)size_mb << 20;
	device.data = vzalloc(device.size);
	if (!device.data)
		return -ENOMEM;
	spin_lock_init(&device.lock);
	atomic64_set(&device.bytes_written, 0);
	atomic64_set(&device.corruptions, 0);
	atomic64_set(&device.next_status_bytes, DEMENTIA_STATUS_BYTES);
	device.rng_state = seed ? seed : get_random_u64();
	if (!device.rng_state)
		device.rng_state = 0x9e3779b97f4a7c15ULL;
	device.event_progress_bytes = 0;
	device.interval_jitter_ppm = dementia_sample_jitter_locked(&device);

	device.major = register_blkdev(0, DEMENTIA_NAME);
	if (device.major < 0) {
		error = device.major;
		goto free_data;
	}

	device.tag_set.ops = &dementia_mq_ops;
	device.tag_set.nr_hw_queues = 1;
	device.tag_set.queue_depth = 128;
	device.tag_set.numa_node = NUMA_NO_NODE;
	device.tag_set.flags = BLK_MQ_F_SHOULD_MERGE;
	device.tag_set.driver_data = &device;
	error = blk_mq_alloc_tag_set(&device.tag_set);
	if (error)
		goto unregister_block;

	device.disk = blk_mq_alloc_disk(&device.tag_set, &limits, &device);
	if (IS_ERR(device.disk)) {
		error = PTR_ERR(device.disk);
		goto free_tag_set;
	}
	device.disk->major = device.major;
	device.disk->first_minor = 0;
	device.disk->minors = 1;
	device.disk->fops = &dementia_fops;
	device.disk->private_data = &device;
	device.disk->flags |= GENHD_FL_NO_PART;
	strscpy(device.disk->disk_name, DEMENTIA_NAME "0", DISK_NAME_LEN);
	set_capacity(device.disk, device.size >> DEMENTIA_SECTOR_SHIFT);
	error = add_disk(device.disk);
	if (error)
		goto put_disk;

	pr_info(DEMENTIA_NAME ": /dev/dementia0 ready size=%u MiB mode=%s seed=%llu trigger_after_mb=%llu event_interval_mb=%u event_always=%u event_jitter_pct=%u decay_over_mb=%u final_interval_mb=%u\n",
		size_mb, mode, (unsigned long long)device.rng_state,
		trigger_after_mb, event_interval_mb, event_always,
		event_jitter_pct, decay_over_mb, final_interval_mb);
	return 0;

put_disk:
	put_disk(device.disk);
free_tag_set:
	blk_mq_free_tag_set(&device.tag_set);
unregister_block:
	unregister_blkdev(device.major, DEMENTIA_NAME);
free_data:
	vfree(device.data);
	return error;
}

static void __exit dementia_exit(void)
{
	del_gendisk(device.disk);
	put_disk(device.disk);
	blk_mq_free_tag_set(&device.tag_set);
	unregister_blkdev(device.major, DEMENTIA_NAME);
	vfree(device.data);
	pr_info(DEMENTIA_NAME ": removed after %lld bytes written and %lld corruptions\n",
		atomic64_read(&device.bytes_written),
		atomic64_read(&device.corruptions));
}

module_init(dementia_init);
module_exit(dementia_exit);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("dementia-linux laboratory");
MODULE_DESCRIPTION("RAM-backed block device for controlled swap corruption experiments");
