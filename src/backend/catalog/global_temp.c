/*-------------------------------------------------------------------------
 *
 * global_temp.c
 *	  Global temporary relation management.
 *
 * Throughout this code, "GTR" means any global temporary relation (table,
 * index, TOAST table, partitioned table, etc.), as opposed to "GTT", which
 * the documentation uses to refer to global temporary tables.
 *
 * This tracks all global temporary relations used in this session, as well
 * as any local storage created for them, and which global temporary
 * relations have data in which sessions.  For each global temporary
 * relation used, it holds the session-local values of certain pg_class and
 * pg_index fields (relfilenode, statistics, frozen XIDs, and index
 * validity), which override the catalog values in this session.  Changes
 * to these values are transactional.
 *
 * When a global temporary relation is created or first opened, it is
 * initialized for use, which (for most relkinds) includes creating local
 * storage for it.  All global temporary relations used and all local
 * storage created is tracked, taking into account (sub)transaction
 * rollback --- a rollback can undo the effects of creating or opening a
 * global temporary relation, including the creation of local storage.  If
 * a global temporary relation is first opened in a (sub)transaction which
 * is then rolled back, it is reinitialized the next time it is opened.
 * The exception is an index, whose storage is deleted by a rollback if and
 * only if its table's storage is (see gtr_tie_index_to_heap_storage() and
 * gtr_tie_indexes_to_heap_storage()).
 * When the backend exits, all locally created storage is deleted.
 *
 * Relcache invalidation messages are passed on to code here so that it can
 * deal with other backends dropping global temporary relations.  If a
 * global temporary relation used by this backend is dropped by another
 * backend, all local storage created for the relation in this backend is
 * deleted.
 *
 * A shared hash table records, for each global temporary relation in each
 * database, the number of sessions that have data in it.  This is used to
 * prevent DDL that would need to check or rewrite the relation's contents
 * (e.g., adding a constraint or a unique index) if any other session has
 * data in it, since there is no way to access the local storage of other
 * backends.  A relation is counted as "having data" in a session once its
 * local storage has been extended beyond zero size.  Thus, DDL is not
 * blocked by other sessions that have only opened the relation, without
 * ever writing to it.  Note that an index's storage is non-empty as soon as
 * it is built (it has a metapage), so a session that has opened a table
 * with indexes, without inserting any rows, may still be counted as having
 * data in the indexes, though not in the table itself.
 *
 * A session's has_data flag for a relation is set as soon as its storage is
 * extended, but clearing it is deferred until main transaction commit (see
 * gtr_update_has_data()).  This keeps the abort path free of shared memory
 * allocation.
 *
 * A global temporary relation that has not been opened by any backend has
 * no physical storage.  Thus it must have a shared dependency on its
 * tablespace to prevent the tablespace from being dropped.
 *
 * Lock ordering: InitGlobalTempRelation() runs inside the relcache, when a
 * relation is first opened, under whatever lock the caller holds on it.  It
 * never opens or locks any other relation (for an index, it checks whether
 * the index's table has data using this session's storage records, rather
 * than opening the table), so it cannot introduce any lock-order problems.
 *
 * Copyright (c) 2026, PostgreSQL Global Development Group
 *
 * IDENTIFICATION
 *	  src/backend/catalog/global_temp.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/amapi.h"
#include "access/genam.h"
#include "access/htup_details.h"
#include "access/multixact.h"
#include "access/parallel.h"
#include "access/relation.h"
#include "access/table.h"
#include "access/tableam.h"
#include "access/xact.h"
#include "access/xlogutils.h"
#include "catalog/global_temp.h"
#include "catalog/index.h"
#include "catalog/indexing.h"
#include "catalog/partition.h"
#include "catalog/pg_global_temp_statistic.h"
#include "catalog/pg_global_temp_statistic_ext_data.h"
#include "catalog/pg_inherits.h"
#include "catalog/pg_statistic_ext_data.h"
#include "catalog/storage.h"
#include "commands/sequence.h"
#include "commands/tablecmds.h"
#include "funcapi.h"
#include "lib/dshash.h"
#include "miscadmin.h"
#include "storage/lwlock.h"
#include "storage/proc.h"
#include "storage/procarray.h"
#include "storage/shmem.h"
#include "storage/subsystems.h"
#include "utils/builtins.h"
#include "utils/catcache.h"
#include "utils/fmgroids.h"
#include "utils/fmgrprotos.h"
#include "utils/inval.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/syscache.h"
#include "utils/tuplestore.h"

/*
 * GtrInfoHistory
 *
 *	Linked list recording the history of edits made to the information held
 *	about a global temporary relation in a transaction.  When any of the
 *	relation's info is edited in a transaction or subtransaction, the old
 *	values are copied and added to the end of the linked list, allowing the
 *	changes to be restored on rollback or subrollback.  The head of the list
 *	reflects the current values.
 */
typedef struct GtrInfoHistory
{
	GtrInfo		info;			/* the relation's session-local info */
	SubTransactionId subid;		/* subxact ID in which it was edited */
	struct GtrInfoHistory *prev;	/* previous version, for (sub)rollback */
} GtrInfoHistory;

/*
 * gtr_entries
 *
 *	Hash table tracking the details of all global temporary relations that we
 *	have created or opened in this backend.
 */
typedef struct GtrEntry
{
	Oid			relid;			/* lookup key: the relation's OID */
	char		relkind;		/* the relation's relkind (immutable) */
	bool		has_data;		/* counted as having data in the shared usage
								 * table? */
	bool		clear_pending;	/* has_data to be cleared at end of xact? */
	char		stats_state;	/* validity of column statistics (see
								 * GlobalTempRelationStatsAreValid()) */
	GtrInfoHistory history;		/* history of rel's session-local info */
	SubTransactionId created_subid; /* entry was created in current xact */
	SubTransactionId dropped_subid; /* dropped with another subid set */
} GtrEntry;

static HTAB *gtr_entries;

/* Values of GtrEntry.stats_state */
#define GTR_STATS_VALID		'v' /* column statistics (if any) are valid */
#define GTR_STATS_STALE		's' /* column statistics are stale */
#define GTR_STATS_UNKNOWN	'u' /* needs rechecking */

/*
 * Special value of GtrInfo.stats_natts, meaning that the relation had stale
 * column statistics, which have been deleted (see
 * gtr_remove_stale_statistics()).
 */
#define GTR_STATS_DELETED	(-1)

#define FIND_GTR_ENTRY(relid) \
	(gtr_entries == NULL ? NULL : \
	 hash_search(gtr_entries, &(relid), HASH_FIND, NULL))

/*
 * Does this session currently have data in the relation?  (An entry with a
 * pending clear is still counted in the shared usage table until the end of
 * the transaction, but has no data as far as this session is concerned.)
 */
#define GTR_ENTRY_HAS_DATA(gtr_entry) \
	((gtr_entry)->has_data && !(gtr_entry)->clear_pending)

/*
 * eoxact_list[]
 *
 *	List of relids of GtrEntry's that (might) need AtEOXact cleanup work.  As
 *	with the relcache's eoxact_list[], this list intentionally has limited
 *	size, and we switch to a full hash table traversal if the list overflows.
 */
#define MAX_EOXACT_LIST 32
static Oid	eoxact_list[MAX_EOXACT_LIST];
static int	eoxact_list_len = 0;
static bool eoxact_list_overflowed = false;

#define EOXactListAdd(relid) \
	do { \
		if (eoxact_list_len < MAX_EOXACT_LIST) \
			eoxact_list[eoxact_list_len++] = (relid); \
		else \
			eoxact_list_overflowed = true; \
	} while (0)

/*
 * GtrStorageOwner
 *
 *	Linked list recording the relation that owns some storage, and any previous
 *	owners it had, if ownership was transferred in the current transaction (see
 *	TransferGlobalTempRelationStorage()).  As with GtrInfoHistory, this allows
 *	the previous owner to be restored on rollback or subrollback.
 */
typedef struct GtrStorageOwner
{
	Oid			relid;			/* OID of relation owning the storage */
	SubTransactionId subid;		/* subxact ID in which it was transferred */
	struct GtrStorageOwner *prev;	/* previous owner, for (sub)rollback */
} GtrStorageOwner;

/*
 * gtr_storage
 *
 *	Hash table to track storage created by this backend for global temporary
 *	relations.
 */
typedef struct GtrStorageEntry
{
	RelFileLocator rlocator;	/* lookup key: relfilelocator of storage */
	GtrStorageOwner owner;		/* relation owning the storage */
	bool		is_nonempty;	/* is the storage non-empty? */
	SubTransactionId created_subid; /* storage was created in current xact */
	SubTransactionId dropped_subid; /* dropped with another subid set */
} GtrStorageEntry;

static HTAB *gtr_storage;

#define FIND_STORAGE_ENTRY(rlocator) \
	(gtr_storage == NULL ? NULL : \
	 hash_search(gtr_storage, &(rlocator), HASH_FIND, NULL))

/*
 * eoxact_storage_list[]
 *
 *	List of relfilelocators of storage that (might) need AtEOXact cleanup
 *	work.  As with the relcache's eoxact_list[], this list intentionally has
 *	limited size, and we switch to a full hash table traversal if the list
 *	overflows.
 */
#define MAX_EOXACT_STORAGE_LIST 32
static RelFileLocator eoxact_storage_list[MAX_EOXACT_STORAGE_LIST];
static int	eoxact_storage_list_len = 0;
static bool eoxact_storage_list_overflowed = false;

#define EOXactStorageListAdd(rlocator) \
	do { \
		if (eoxact_storage_list_len < MAX_EOXACT_STORAGE_LIST) \
			eoxact_storage_list[eoxact_storage_list_len++] = (rlocator); \
		else \
			eoxact_storage_list_overflowed = true; \
	} while (0)

/*
 * Invalidation message handling:
 *
 *	gtrs_invalidated
 *		OIDs of global temporary relations that we are using, for which we
 *		have received an invalidation message.
 *
 *	gtrs_dropped
 *		OIDs of global temporary relations that we were using, which have been
 *		dropped by another backend (excludes locally dropped relations).
 *
 *	processed_dropped_subid
 *		Subtransaction ID in which we processed global temporary relations
 *		dropped by other backends.
 */
static List *gtrs_invalidated = NIL;
static List *gtrs_dropped = NIL;
static SubTransactionId processed_dropped_subid = InvalidSubTransactionId;

/*
 * update_global_temp_frozenxids
 *
 *	Flag indicating that this backend's gtt_frozenxid and gtt_minmxid need to
 *	be updated at the end of the transaction.  See comments in
 *	UpdateGlobalTempFrozenXids().
 */
static bool update_global_temp_frozenxids = false;

/*
 * Subtransaction ID in which we executed DISCARD GLOBAL TEMP.
 */
static SubTransactionId discard_subid = InvalidSubTransactionId;

/*
 * gtr_shared_usage
 *
 *	Shared hash table recording which global temporary relations have data in
 *	them, across all databases and backends.  For each relation, "usage_count"
 *	records the number of backends (including us) that have data in the
 *	relation.  Entries are removed when the usage count hits zero.
 */
typedef struct GtrSharedUsageKey
{
	Oid			dbid;			/* DB containing global temporary relation */
	Oid			relid;			/* OID of global temporary relation */
} GtrSharedUsageKey;

typedef struct GtrSharedUsageEntry
{
	GtrSharedUsageKey key;		/* lookup key: (dbid, relid) of relation */
	int			usage_count;	/* number of backends with data in it */
} GtrSharedUsageEntry;

static const dshash_parameters gtr_shared_usage_params = {
	sizeof(GtrSharedUsageKey),
	sizeof(GtrSharedUsageEntry),
	dshash_memcmp,
	dshash_memhash,
	dshash_memcpy,
	LWTRANCHE_GLOBAL_TEMP_REL_USAGE_HASH
};

static dsa_area *gtr_shared_usage_dsa;
static dshash_table *gtr_shared_usage;

/*
 * gtr_shmem_control
 *
 *	Shared memory state for the global temporary relation shared usage table.
 */
typedef struct GlobalTempRelShmemControl
{
	dsa_handle dsa_handle;		/* usage table's DSA handle */
	dshash_table_handle dshash_handle;	/* usage table's dshash handle */
} GlobalTempRelShmemControl;

static GlobalTempRelShmemControl *gtr_shmem_control;

/*
 * GlobalTempRelShmemCallbacks
 *
 *	Callbacks to register our shared memory requirements and initialize it.
 */
static void
gtr_shmem_request(void *arg)
{
	ShmemRequestStruct(.name = "Global Temporary Relation Usage Table",
					   .size = sizeof(GlobalTempRelShmemControl),
					   .ptr = (void **) &gtr_shmem_control,
		);
}

static void
gtr_shmem_init(void *arg)
{
	gtr_shmem_control->dsa_handle = DSA_HANDLE_INVALID;
	gtr_shmem_control->dshash_handle = DSHASH_HANDLE_INVALID;
}

const ShmemCallbacks GlobalTempRelShmemCallbacks = {
	.request_fn = gtr_shmem_request,
	.init_fn = gtr_shmem_init,
};

/*
 * gtr_init_storage_table
 *
 *	Initialize the hash table recording local storage created for global
 *	temporary relations, if not already done.
 */
static void
gtr_init_storage_table(void)
{
	if (gtr_storage == NULL)
	{
		HASHCTL		ctl;

		ctl.keysize = sizeof(RelFileLocator);
		ctl.entrysize = sizeof(GtrStorageEntry);

		gtr_storage = hash_create("Global temporary relation storage table",
								  128, &ctl, HASH_ELEM | HASH_BLOBS);
	}
}

/*
 * gtr_entry_get_locator
 *
 *	Get the relfilelocator of a GtrEntry's current storage.
 */
static void
gtr_entry_get_locator(GtrEntry *gtr_entry, RelFileLocator *rlocator)
{
	if (gtr_entry->history.info.reltablespace != 0)
		rlocator->spcOid = gtr_entry->history.info.reltablespace;
	else
		rlocator->spcOid = MyDatabaseTableSpace;
	rlocator->dbOid = MyDatabaseId;
	rlocator->relNumber = gtr_entry->history.info.relfilenode;
}

/*
 * gtr_relation_uses_storage
 *
 *	Test whether a global temporary relation might currently be using the
 *	specified storage in this session.  If we don't know about the relation,
 *	assume that it is.
 */
static bool
gtr_relation_uses_storage(Oid relid, RelFileLocator rlocator)
{
	GtrEntry   *gtr_entry = FIND_GTR_ENTRY(relid);
	RelFileLocator current_rlocator;

	if (gtr_entry == NULL)
		return true;

	gtr_entry_get_locator(gtr_entry, &current_rlocator);

	return RelFileLocatorEquals(current_rlocator, rlocator);
}

/*
 * gtr_storage_dropped
 *
 *	Invalidate a global temporary relation whose storage has been dropped.
 *
 *	This is called as part of AtEO(Sub)Xact cleanup if storage creation is
 *	rolled back, or storage deletion is committed.  This can happen several
 *	different ways:
 *
 *	- The relation was initialized in a transaction which was then rolled
 *	  back, causing the local storage created during initialization to be
 *	  dropped.
 *
 *	- An operation like REPACK or TRUNCATE was committed and the old storage
 *	  was dropped.
 *
 *	- An operation like REPACK or TRUNCATE was rolled back and the new storage
 *	  was dropped.  The old storage may or may not still exist, depending on
 *	  when it was created.
 *
 *	- The table itself was dropped.
 *
 *	Here, we have no way to distinguish between these cases, so we just mark
 *	the relation's relcache entry as invalid (if it still has one), forcing it
 *	to be reloaded and reinitialized when it is next opened.  New storage for
 *	the relation will then be created, if needed.
 */
static void
gtr_storage_dropped(Oid relid, RelFileLocator rlocator)
{
	GtrEntry   *gtr_entry = FIND_GTR_ENTRY(relid);

	/* If the relation is still in the relcache, mark it as invalid */
	RelationMarkInvalid(relid);

	/*
	 * If this was the relation's current storage, it no longer has any data.
	 * Its entry might not otherwise need cleaning up, if it is an index whose
	 * entry is older than its storage (see
	 * gtr_tie_indexes_to_heap_storage()), so arrange for its has_data flag to
	 * be cleared at the end of the transaction.
	 */
	if (gtr_entry != NULL && gtr_entry->has_data &&
		gtr_relation_uses_storage(relid, rlocator))
	{
		gtr_entry->clear_pending = true;
		EOXactListAdd(relid);
	}

	/*
	 * Remove the hash entry for the dropped storage, forcing the relation to
	 * create new storage if its relfilenode points to this storage after it
	 * is reloaded.
	 */
	(void) hash_search(gtr_storage, &rlocator, HASH_REMOVE, NULL);
}

/*
 * AtEOXact_CleanupStorage
 *
 *	Clean up the storage record for a single global temporary relation at
 *	main-transaction commit or abort.
 *
 *	NB: this processing must be idempotent, because EOXactStorageListAdd()
 *	doesn't bother to prevent duplicate entries in eoxact_storage_list[].
 */
static void
AtEOXact_CleanupStorage(GtrStorageEntry *storage_entry, bool isCommit)
{
	/*
	 * If the storage was transferred to a different relation in this
	 * transaction, forget its previous owner on commit, or restore it on
	 * rollback.
	 */
	if (storage_entry->owner.subid != InvalidSubTransactionId)
	{
		GtrStorageOwner *prev = storage_entry->owner.prev;

		/* The saved owner should be the one prior to this transaction */
		Assert(prev != NULL &&
			   prev->subid == InvalidSubTransactionId &&
			   prev->prev == NULL);

		if (isCommit)
		{
			storage_entry->owner.subid = InvalidSubTransactionId;
			storage_entry->owner.prev = NULL;
		}
		else
			storage_entry->owner = *prev;
	}

	/*
	 * If the storage no longer exists after this transaction ends, the global
	 * temporary relation that was using it may no longer have any storage.
	 * Mark the relation as invalid and remove the storage hash entry, forcing
	 * the relation to be reinitialized and have new storage created, if
	 * necessary, when it is next loaded.  Otherwise, reset the hash entry's
	 * subids to InvalidSubTransactionId.
	 */
	if ((isCommit && storage_entry->dropped_subid != InvalidSubTransactionId) ||
		(!isCommit && storage_entry->created_subid != InvalidSubTransactionId))
	{
		gtr_storage_dropped(storage_entry->owner.relid, storage_entry->rlocator);
	}
	else
	{
		storage_entry->created_subid = InvalidSubTransactionId;
		storage_entry->dropped_subid = InvalidSubTransactionId;
	}
}

/*
 * AtEOSubXact_CleanupStorage
 *
 *	Clean up the storage record for a single global temporary relation at
 *	subtransaction commit or abort.
 *
 *	NB: this processing must be idempotent, because EOXactStorageListAdd()
 *	doesn't bother to prevent duplicate entries in eoxact_storage_list[].
 */
static void
AtEOSubXact_CleanupStorage(GtrStorageEntry *storage_entry, bool isCommit,
						   SubTransactionId mySubid,
						   SubTransactionId parentSubid)
{
	/*
	 * Was the storage transferred to a different relation in the current
	 * subtransaction?
	 *
	 * On subcommit, mark it as transferred in the parent, instead, and
	 * discard the previous owner, if that was also set in the parent.  On
	 * subrollback, restore the previous owner.
	 */
	if (storage_entry->owner.subid == mySubid)
	{
		GtrStorageOwner *prev = storage_entry->owner.prev;

		Assert(prev != NULL && prev->subid <= parentSubid);

		if (isCommit)
		{
			storage_entry->owner.subid = parentSubid;
			if (prev->subid == parentSubid)
				storage_entry->owner.prev = prev->prev;
		}
		else
			storage_entry->owner = *prev;
	}

	/*
	 * Is it storage created in the current subtransaction?
	 *
	 * During subcommit, mark it as belonging to the parent, instead, as long
	 * as it has not been deleted.  Otherwise, the global temporary relation
	 * that was using this storage may no longer have any storage; mark the
	 * relation as invalid and remove the storage hash entry, forcing the
	 * relation to be reinitialized and have new storage created, if
	 * necessary.
	 */
	if (storage_entry->created_subid == mySubid)
	{
		Assert(storage_entry->dropped_subid == mySubid ||
			   storage_entry->dropped_subid == InvalidSubTransactionId);

		if (isCommit &&
			storage_entry->dropped_subid == InvalidSubTransactionId)
			storage_entry->created_subid = parentSubid;
		else
		{
			gtr_storage_dropped(storage_entry->owner.relid,
								storage_entry->rlocator);
			return;
		}
	}

	/* Update the storage dropped subid */
	if (storage_entry->dropped_subid == mySubid)
	{
		if (isCommit)
			storage_entry->dropped_subid = parentSubid;
		else
			storage_entry->dropped_subid = InvalidSubTransactionId;
	}
}

/*
 * gtr_set_has_data
 *
 *	Record that this backend has data in a global temporary relation, adding
 *	our contribution to its count in the shared usage hash table, if we
 *	haven't already done so.  This also cancels any pending clear.
 *
 *	NOTE: This is intentionally idempotent.  All updates to GtrEntry.has_data
 *	should use this function or gtr_clear_has_data(), to ensure that the
 *	entry's has_data field and its contribution to the shared usage count are
 *	kept in sync.
 *
 *	This may need to allocate shared memory, so it must not be called during
 *	transaction abort.  That is guaranteed by the fact that a relation's
 *	has_data flag is never cleared until main transaction commit (see
 *	gtr_update_has_data()), so a rollback can never cause it to be set.
 */
static void
gtr_set_has_data(GtrEntry *gtr_entry)
{
	gtr_entry->clear_pending = false;

	if (!gtr_entry->has_data)
	{
		GtrSharedUsageKey usage_key;
		GtrSharedUsageEntry *usage_entry;
		bool		found;

		/* Caller is assumed to have initialized the shared usage hash table */
		Assert(gtr_shared_usage != NULL);

		/* Add/update shared usage entry */
		usage_key.dbid = MyDatabaseId;
		usage_key.relid = gtr_entry->relid;
		usage_entry = dshash_find_or_insert(gtr_shared_usage, &usage_key,
											&found);

		if (found)
			usage_entry->usage_count++;
		else
			usage_entry->usage_count = 1;

		dshash_release_lock(gtr_shared_usage, usage_entry);

		/* Shared usage update succeeded; update the entry to match */
		gtr_entry->has_data = true;
	}
}

/*
 * gtr_clear_has_data
 *
 *	Record that this backend no longer has data in a global temporary
 *	relation, removing our contribution to its count in the shared usage hash
 *	table, if we haven't already done so.
 *
 *	NOTE: This is intentionally idempotent.  All updates to GtrEntry.has_data
 *	should use this function or gtr_set_has_data(), to ensure that the entry's
 *	has_data field and its contribution to the shared usage count are kept in
 *	sync.
 *
 *	This only ever releases shared memory, so it is safe to call during
 *	transaction abort and at backend exit.  For that reason, a
 *	missing shared usage entry is reported as a WARNING, rather than an ERROR.
 */
static void
gtr_clear_has_data(GtrEntry *gtr_entry)
{
	gtr_entry->clear_pending = false;

	if (gtr_entry->has_data)
	{
		GtrSharedUsageKey usage_key;
		GtrSharedUsageEntry *usage_entry;

		/* If we have data, the shared usage table must be initialized */
		Assert(gtr_shared_usage != NULL);

		/* Update/delete shared usage entry */
		usage_key.dbid = MyDatabaseId;
		usage_key.relid = gtr_entry->relid;
		usage_entry = dshash_find(gtr_shared_usage, &usage_key, true);

		if (usage_entry == NULL)
			elog(WARNING,
				 "shared usage entry for global temporary relation %u not found",
				 gtr_entry->relid);
		else if (usage_entry->usage_count > 1)
		{
			/* Other backends still have data in the relation */
			usage_entry->usage_count--;
			dshash_release_lock(gtr_shared_usage, usage_entry);
		}
		else
		{
			/* No more backends with data in the relation */
			dshash_delete_entry(gtr_shared_usage, usage_entry);
		}

		gtr_entry->has_data = false;
	}
}

/*
 * gtr_init_usage_table
 *
 *	Initialize the shared usage hash tables for global temporary relations,
 *	if not already done.
 */
static void
gtr_init_usage_table(void)
{
	if (gtr_shared_usage == NULL)
	{
		MemoryContext oldcontext;

		/* Use a lock to ensure only one process creates the table */
		LWLockAcquire(GlobalTempRelUsageInitLock, LW_EXCLUSIVE);

		/* Be sure any local memory allocated by DSA routines is persistent */
		oldcontext = MemoryContextSwitchTo(TopMemoryContext);

		if (gtr_shmem_control->dshash_handle == DSHASH_HANDLE_INVALID)
		{
			/* Initialize dynamic shared hash table to track shared usage */
			gtr_shared_usage_dsa = dsa_create(LWTRANCHE_GLOBAL_TEMP_REL_USAGE_DSA);
			dsa_pin(gtr_shared_usage_dsa);
			dsa_pin_mapping(gtr_shared_usage_dsa);

			gtr_shared_usage = dshash_create(gtr_shared_usage_dsa,
											 &gtr_shared_usage_params, NULL);

			/* Store handles in shared memory for other backends to use */
			gtr_shmem_control->dsa_handle = dsa_get_handle(gtr_shared_usage_dsa);
			gtr_shmem_control->dshash_handle =
				dshash_get_hash_table_handle(gtr_shared_usage);
		}
		else
		{
			/* Attach to existing dynamic shared hash table */
			gtr_shared_usage_dsa = dsa_attach(gtr_shmem_control->dsa_handle);
			dsa_pin_mapping(gtr_shared_usage_dsa);

			gtr_shared_usage = dshash_attach(gtr_shared_usage_dsa,
											 &gtr_shared_usage_params,
											 gtr_shmem_control->dshash_handle,
											 NULL);
		}

		MemoryContextSwitchTo(oldcontext);
		LWLockRelease(GlobalTempRelUsageInitLock);
	}
}

/*
 * gtr_storage_has_data
 *
 *	Test whether a GtrEntry's current storage is non-empty.
 */
static bool
gtr_storage_has_data(GtrEntry *gtr_entry)
{
	RelFileLocator rlocator;
	GtrStorageEntry *storage_entry;

	if (!RELKIND_HAS_STORAGE(gtr_entry->relkind))
		return false;

	gtr_entry_get_locator(gtr_entry, &rlocator);
	storage_entry = FIND_STORAGE_ENTRY(rlocator);

	return (storage_entry != NULL && storage_entry->is_nonempty);
}

/*
 * gtr_update_has_data
 *
 *	Update a GtrEntry's has_data state, and its shared usage record, based on
 *	whether or not it has non-empty storage.
 *
 *	If the relation has gained data, it is recorded as having data
 *	immediately, so that other sessions see it straight away.  However, if it
 *	has lost its data (e.g., because DISCARD or REINDEX assigned it new, empty
 *	storage), the change is deferred until main transaction commit, by
 *	setting clear_pending.  Until then, the relation continues to be counted
 *	as having data in the shared usage table, which errs on the safe side if
 *	other sessions check it.  This also means that a rollback can never cause
 *	the relation to gain data that it didn't already have, so the abort path
 *	never needs to allocate shared memory (see gtr_set_has_data()).
 */
static void
gtr_update_has_data(GtrEntry *gtr_entry)
{
	if (gtr_storage_has_data(gtr_entry))
	{
		gtr_init_usage_table();
		gtr_set_has_data(gtr_entry);
	}
	else if (gtr_entry->has_data && !gtr_entry->clear_pending)
	{
		gtr_entry->clear_pending = true;
		EOXactListAdd(gtr_entry->relid);
	}
}

/*
 * gtr_finalize_has_data
 *
 *	Bring a GtrEntry's has_data state up to date at main transaction end,
 *	performing any clear that was deferred by gtr_update_has_data().
 */
static void
gtr_finalize_has_data(GtrEntry *gtr_entry, bool isCommit)
{
	if (gtr_storage_has_data(gtr_entry))
	{
		/* See gtr_update_has_data(): rollback cannot add data */
		Assert(isCommit || gtr_entry->has_data);
		gtr_init_usage_table();
		gtr_set_has_data(gtr_entry);
	}
	else
		gtr_clear_has_data(gtr_entry);
}

/*
 * gtr_init_entry_table
 *
 *	Initialize the hash table used to track all global temporary relations
 *	created or opened in this backend, if not already done.
 */
static void
gtr_init_entry_table(void)
{
	if (gtr_entries == NULL)
	{
		HASHCTL		ctl;

		ctl.keysize = sizeof(Oid);
		ctl.entrysize = sizeof(GtrEntry);

		gtr_entries = hash_create("Global temporary relations",
								  128, &ctl, HASH_ELEM | HASH_BLOBS);
	}
}

/*
 * gtr_get_info_for_update
 *
 *	Get an updatable copy of a GtrEntry's GtrInfo.  The returned struct can be
 *	directly edited, and any changes made will be automatically saved/reverted
 *	on (sub)commit/rollback.
 */
static GtrInfo *
gtr_get_info_for_update(GtrEntry *gtr_entry)
{
	SubTransactionId mySubid = GetCurrentSubTransactionId();

	/* Is this the first time updating the info in this (sub)transaction? */
	if (gtr_entry->history.subid != mySubid)
	{
		MemoryContext oldcontext;
		GtrInfoHistory *history;

		/*
		 * Save a copy of the relation's info to history, in case of
		 * (sub)rollback, using the main transaction's memory context, so that
		 * the copy is automatically freed at the end of the transaction.
		 */
		oldcontext = MemoryContextSwitchTo(TopTransactionContext);

		history = palloc_object(GtrInfoHistory);
		*history = gtr_entry->history;

		gtr_entry->history.subid = mySubid;
		gtr_entry->history.prev = history;

		MemoryContextSwitchTo(oldcontext);

		/* Flag the entry for eoxact cleanup */
		EOXactListAdd(gtr_entry->relid);
	}
	return &gtr_entry->history.info;
}

/*
 * gtr_lower_global_temp_frozen_xids
 *
 *	Immediately lower this backend's advertised gtt_frozenxid and gtt_minmxid,
 *	if necessary, to cover a global temporary relation that has just acquired
 *	valid frozen XIDs.
 *
 *	Lowering these values is always safe, even if the transaction is later
 *	rolled back, since they are recomputed from scratch at the end of the
 *	transaction.  Doing it straight away is necessary, because the recompute
 *	happens after ProcArrayEndTransaction(), so there would otherwise be a
 *	window in which our XID is no longer running, but our advertised values
 *	don't yet cover our data, allowing another backend to advance datfrozenxid
 *	past XIDs in it.  (This applies on abort too, since storage that has been
 *	written to remains non-empty after a rollback.)
 */
static void
gtr_lower_global_temp_frozen_xids(TransactionId relfrozenxid,
								  MultiXactId relminmxid)
{
	if (TransactionIdIsValid(relfrozenxid) &&
		(!TransactionIdIsValid(MyProc->gtt_frozenxid) ||
		 TransactionIdPrecedes(relfrozenxid, MyProc->gtt_frozenxid)))
		MyProc->gtt_frozenxid = relfrozenxid;

	if (MultiXactIdIsValid(relminmxid) &&
		(!MultiXactIdIsValid(MyProc->gtt_minmxid) ||
		 MultiXactIdPrecedes(relminmxid, MyProc->gtt_minmxid)))
		MyProc->gtt_minmxid = relminmxid;
}

/*
 * gtr_fixup_relfrozenxids
 *
 *	Fixup a global temporary relation's frozen XIDs.  This is necessary when a
 *	relation's storage is extended for the first time, to ensure that it has
 *	valid frozen XIDs.  Likewise, if the relation loses its data, we set its
 *	frozen XIDs back to invalid so that it doesn't prevent datfrozenxid from
 *	advancing.
 */
static void
gtr_fixup_relfrozenxids(GtrEntry *gtr_entry, bool transactional)
{
	GtrInfo    *gtr_info = &gtr_entry->history.info;

	if (GTR_ENTRY_HAS_DATA(gtr_entry) && RELKIND_HAS_TABLE_AM(gtr_entry->relkind))
	{
		/* The relation needs valid frozen XIDs */
		if (!TransactionIdIsValid(gtr_info->relfrozenxid) ||
			!MultiXactIdIsValid(gtr_info->relminmxid))
		{
			if (transactional)
				gtr_info = gtr_get_info_for_update(gtr_entry);

			if (!TransactionIdIsValid(gtr_info->relfrozenxid))
				gtr_info->relfrozenxid = RecentXmin;
			if (!MultiXactIdIsValid(gtr_info->relminmxid))
				gtr_info->relminmxid = GetOldestMultiXactId();

			gtr_lower_global_temp_frozen_xids(gtr_info->relfrozenxid,
											  gtr_info->relminmxid);

			RelationReloadGtrInfo(gtr_entry->relid);
			update_global_temp_frozenxids = true;
		}
	}
	else
	{
		/* Make sure the frozen XIDs are set invalid */
		if (TransactionIdIsValid(gtr_info->relfrozenxid) ||
			MultiXactIdIsValid(gtr_info->relminmxid))
		{
			if (transactional)
				gtr_info = gtr_get_info_for_update(gtr_entry);

			gtr_info->relfrozenxid = InvalidTransactionId;
			gtr_info->relminmxid = InvalidMultiXactId;

			RelationReloadGtrInfo(gtr_entry->relid);
			update_global_temp_frozenxids = true;
		}
	}
}

/*
 * gtr_update_global_temp_frozen_xids
 *
 *	Update this backend's gtt_frozenxid and gtt_minmxid values, setting them
 *	to the minimum relfrozenxid and relminmxid values over all global
 *	temporary tables that we have data in.
 */
static void
gtr_update_global_temp_frozen_xids(void)
{
	TransactionId min_relfrozenxid = InvalidTransactionId;
	MultiXactId min_relminmxid = InvalidMultiXactId;

	if (gtr_entries)
	{
		HASH_SEQ_STATUS status;
		GtrEntry   *gtr_entry;

		/* Scan all entries for the new minimum xid values */
		hash_seq_init(&status, gtr_entries);
		while ((gtr_entry = hash_seq_search(&status)) != NULL)
		{
			TransactionId relfrozenxid = gtr_entry->history.info.relfrozenxid;
			MultiXactId relminmxid = gtr_entry->history.info.relminmxid;

			/* Ignore relations that don't hold unfrozen XIDs */
			if (!TransactionIdIsValid(relfrozenxid) ||
				!MultiXactIdIsValid(relminmxid))
				continue;

			/* Update the minimum xid values */
			Assert(TransactionIdIsNormal(relfrozenxid));

			if (!TransactionIdIsValid(min_relfrozenxid) ||
				TransactionIdPrecedes(relfrozenxid, min_relfrozenxid))
				min_relfrozenxid = relfrozenxid;

			if (!MultiXactIdIsValid(min_relminmxid) ||
				MultiXactIdPrecedes(relminmxid, min_relminmxid))
				min_relminmxid = relminmxid;
		}
	}

	/* Store the new minimum values in our PGPROC struct */
	MyProc->gtt_frozenxid = min_relfrozenxid;
	MyProc->gtt_minmxid = min_relminmxid;
}

/*
 * gtr_remove_entry
 *
 *	Remove a GtrEntry that is no longer needed from the hash table, taking
 *	care to remove any shared usage record that it has.  This only ever
 *	releases shared memory, so it is safe during abort.
 *
 *	The relation's relcache entry (if any) is marked as invalid, so that the
 *	relation is reinitialized, if it is reopened.  This is needed even if its
 *	storage has been dropped (see gtr_storage_dropped()), since a partitioned
 *	relation has no storage.
 */
static void
gtr_remove_entry(GtrEntry *gtr_entry)
{
	Oid			relid = gtr_entry->relid;

	RelationMarkInvalid(relid);
	gtr_clear_has_data(gtr_entry);
	(void) hash_search(gtr_entries, &relid, HASH_REMOVE, NULL);
}

/*
 * gtr_flush_catalog_caches
 *
 *	If a GtrEntry is for a global temporary catalog table, flush this
 *	session's syscache entries for it.  This must be done whenever its storage
 *	is replaced by different storage (e.g., by DISCARD, or by the rollback of
 *	a DISCARD), since the syscache entries were loaded from the old storage.
 *	This is not done using the normal transactional invalidation mechanism,
 *	since storage changes aren't tied to command counter increments.
 */
static void
gtr_flush_catalog_caches(GtrEntry *gtr_entry)
{
	if (gtr_entry->relkind == RELKIND_RELATION &&
		IsGlobalTempCatalogRelation(gtr_entry->relid))
		CatalogCacheFlushCatalog(gtr_entry->relid);
}

/*
 * gtr_info_restored
 *
 *	Do any work needed after a GtrEntry's relation information has been
 *	restored to an earlier version, upon (sub)transaction rollback.
 */
static void
gtr_info_restored(GtrEntry *gtr_entry, const GtrInfo *old_info)
{
	GtrInfo    *gtr_info = &gtr_entry->history.info;

	if (gtr_info->relfilenode != old_info->relfilenode)
		gtr_flush_catalog_caches(gtr_entry);

	/*
	 * If the recorded version of the relation's column statistics changed,
	 * recheck their validity, and queue the relation to have any stale
	 * statistics deleted again, since the rollback may have undone their
	 * deletion (see ProcessInvalidatedGlobalTempRelations()).
	 */
	if (gtr_info->stats_natts != old_info->stats_natts ||
		gtr_info->stats_attversion != old_info->stats_attversion)
	{
		MemoryContext oldcontext = MemoryContextSwitchTo(TopMemoryContext);

		gtr_entry->stats_state = GTR_STATS_UNKNOWN;
		gtrs_invalidated = list_append_unique_oid(gtrs_invalidated,
												  gtr_entry->relid);
		MemoryContextSwitchTo(oldcontext);
	}
}

/*
 * AtEOXact_CleanupGtrEntry
 *
 *	Clean up a single GtrEntry at main-transaction commit or abort.
 *
 *	NB: this processing must be idempotent, because EOXactListAdd()
 *	doesn't bother to prevent duplicate entries in eoxact_list[].
 */
static void
AtEOXact_CleanupGtrEntry(GtrEntry *gtr_entry, bool isCommit)
{
	bool		restored;

	/*
	 * If the entry is no longer needed after this transaction ends, remove it
	 * from the hash table and remove any shared usage records.  Otherwise,
	 * reset the hash entry's subids to InvalidSubTransactionId.
	 */
	if ((isCommit && gtr_entry->dropped_subid != InvalidSubTransactionId) ||
		(!isCommit && gtr_entry->created_subid != InvalidSubTransactionId))
	{
		gtr_remove_entry(gtr_entry);
		return;
	}
	else
	{
		gtr_entry->created_subid = InvalidSubTransactionId;
		gtr_entry->dropped_subid = InvalidSubTransactionId;
	}

	restored = false;

	/*
	 * Was the entry's relation information edited in this transaction?
	 *
	 * On commit, reset the subid, marking it as no longer belonging to a
	 * transaction, and discard any previous copy of the relation information
	 * that was saved in case of rollback.  On rollback, restore the saved
	 * copy, reflecting the state of the relation prior to this transaction,
	 * which must exist, otherwise we would have removed the entry above.
	 */
	if (gtr_entry->history.subid != InvalidSubTransactionId)
	{
		GtrInfoHistory *prev = gtr_entry->history.prev;

		/*
		 * If there's a saved copy, it should be the version that existed
		 * prior to this transaction.
		 */
		Assert(prev == NULL ||
			   (prev->subid == InvalidSubTransactionId &&
				prev->prev == NULL));

		if (isCommit)
		{
			gtr_entry->history.subid = InvalidSubTransactionId;
			gtr_entry->history.prev = NULL;
		}
		else
		{
			GtrInfo		old_info = gtr_entry->history.info;

			Assert(prev != NULL);
			gtr_entry->history = *prev;

			/*
			 * The relcache entry might have been rebuilt since the relation
			 * information was edited (e.g., to process an invalidation
			 * message after a DISCARD), in which case it would still refer to
			 * the new storage, so make sure that it is rebuilt again.
			 */
			RelationMarkInvalid(gtr_entry->relid);

			gtr_info_restored(gtr_entry, &old_info);
			restored = true;
		}
	}

	/*
	 * Finalize the entry's "has data" state and frozen XIDs (rollback of
	 * e.g., REINDEX or DISCARD might change them, and a clear of has_data may
	 * have been deferred until now).  Storage cleanup has already been done
	 * by this point, so storage created in an aborted transaction is no
	 * longer present.
	 */
	if (restored || gtr_entry->clear_pending)
		gtr_finalize_has_data(gtr_entry, isCommit);

	if (restored)
		gtr_fixup_relfrozenxids(gtr_entry, false);
}

/*
 * AtEOSubXact_CleanupGtrEntry
 *
 *	Clean up a single GtrEntry at subtransaction commit or abort.
 *
 *	NB: this processing must be idempotent, because EOXactListAdd()
 *	doesn't bother to prevent duplicate entries in eoxact_list[].
 */
static void
AtEOSubXact_CleanupGtrEntry(GtrEntry *gtr_entry, bool isCommit,
							SubTransactionId mySubid,
							SubTransactionId parentSubid)
{
	/*
	 * Was the entry created in the current subtransaction?
	 *
	 * During subcommit, mark it as created in the parent, instead, as long as
	 * it has not been dropped.  Otherwise, the entry is no longer needed, so
	 * remove it from the hash table and remove any shared usage records.
	 */
	if (gtr_entry->created_subid == mySubid)
	{
		Assert(gtr_entry->dropped_subid == mySubid ||
			   gtr_entry->dropped_subid == InvalidSubTransactionId);

		if (isCommit && gtr_entry->dropped_subid == InvalidSubTransactionId)
			gtr_entry->created_subid = parentSubid;
		else
		{
			gtr_remove_entry(gtr_entry);
			return;
		}
	}

	/* Update the entry's dropped subid */
	if (gtr_entry->dropped_subid == mySubid)
	{
		if (isCommit)
			gtr_entry->dropped_subid = parentSubid;
		else
			gtr_entry->dropped_subid = InvalidSubTransactionId;
	}

	/*
	 * Was the entry's relation information edited in the current
	 * subtransaction?
	 *
	 * On subcommit, mark it as edited in the parent, instead, and discard any
	 * previous copy of the relation information that was saved in case of
	 * subrollback, if it was for the parent subtransaction.  On subrollback,
	 * restore the saved copy of the relation information from the parent
	 * subtransaction (or possibly a lower level), which must exist, otherwise
	 * we would have removed the entry above.
	 */
	if (gtr_entry->history.subid == mySubid)
	{
		GtrInfoHistory *prev = gtr_entry->history.prev;

		/*
		 * If there's a saved copy, it should be a version from the parent
		 * subtransaction, or a lower level.
		 */
		Assert(prev == NULL || prev->subid <= parentSubid);

		if (isCommit)
		{
			gtr_entry->history.subid = parentSubid;
			if (prev != NULL && prev->subid == parentSubid)
				gtr_entry->history.prev = prev->prev;
		}
		else
		{
			GtrInfo		old_info = gtr_entry->history.info;

			Assert(prev != NULL);
			gtr_entry->history = *prev;

			/* As above, make sure that the relcache entry is rebuilt */
			RelationMarkInvalid(gtr_entry->relid);

			gtr_info_restored(gtr_entry, &old_info);

			/* Subrollback (of e.g., REINDEX) might change "has data" */
			gtr_update_has_data(gtr_entry);
			gtr_fixup_relfrozenxids(gtr_entry, false);
		}
	}
}

/*
 * gtr_forget_stale_storage
 *
 *	If the storage that a relation is about to use was created by this session
 *	for a relation that has since been dropped by another session, delete it.
 *	Does nothing if there is no such storage.
 *
 *	This happens if another session's ALTER TABLE recreated an index, giving
 *	the new index the same relfilenode as the old one.  Normally,
 *	ProcessInvalidatedGlobalTempRelations() will already have deleted the old
 *	index's storage, but we get here first if we were waiting for a lock on
 *	the table when the other session committed.
 *
 *	As there, this is done non-transactionally, since the old relation was
 *	dropped by a committed transaction.  The old relation's GtrEntry is left
 *	for ProcessInvalidatedGlobalTempRelations() to deal with.
 */
static void
gtr_forget_stale_storage(Relation relation)
{
	RelFileLocator rlocator = relation->rd_locator;
	GtrStorageEntry *storage_entry = FIND_STORAGE_ENTRY(rlocator);
	GtrEntry   *owner_entry;
	SMgrRelation srel;

	if (storage_entry == NULL ||
		storage_entry->owner.relid == RelationGetRelid(relation) ||
		storage_entry->dropped_subid != InvalidSubTransactionId)
		return;

	/* Ignore relations dropped by us, since that might be rolled back */
	owner_entry = FIND_GTR_ENTRY(storage_entry->owner.relid);
	if (owner_entry == NULL ||
		owner_entry->dropped_subid != InvalidSubTransactionId ||
		SearchSysCacheExists1(RELOID,
							  ObjectIdGetDatum(storage_entry->owner.relid)))
		return;

	srel = smgropen(rlocator, relation->rd_backend);
	smgrdounlinkall(&srel, 1, false);
	smgrclose(srel);

	/* If it was created in this transaction, there's nothing left to undo */
	RelationPreserveStorage(rlocator, false);

	(void) hash_search(gtr_storage, &rlocator, HASH_REMOVE, NULL);
}

/*
 * gtr_find_storage
 *
 *	Find the storage entry for a global temporary relation's current storage in
 *	this session, without opening the relation.  Returns NULL if the relation
 *	has no storage, because it hasn't been initialized in this session.
 */
static GtrStorageEntry *
gtr_find_storage(Oid relid)
{
	GtrEntry   *gtr_entry = FIND_GTR_ENTRY(relid);
	RelFileLocator rlocator;

	if (gtr_entry == NULL ||
		gtr_entry->dropped_subid != InvalidSubTransactionId ||
		!RELKIND_HAS_STORAGE(gtr_entry->relkind))
		return NULL;

	gtr_entry_get_locator(gtr_entry, &rlocator);

	return FIND_STORAGE_ENTRY(rlocator);
}

/*
 * gtr_heap_has_data
 *
 *	Test whether a global temporary table currently has non-empty storage in
 *	this session, without opening it.  A table that hasn't been initialized
 *	in this session has no storage, and so no data.
 */
static bool
gtr_heap_has_data(Oid heapId)
{
	GtrStorageEntry *heap_storage = gtr_find_storage(heapId);

	return (heap_storage != NULL && heap_storage->is_nonempty);
}

/*
 * gtr_tie_index_to_heap_storage
 *
 *	Having just initialized an index, make its new storage last for as long as
 *	its table's current storage.
 *
 *	If the table was initialized before the index, in an outer subtransaction
 *	or an earlier transaction, then its storage will survive a rollback of the
 *	current (sub)transaction.  If the index's storage did not survive too, the
 *	index would have to be reinitialized the next time it was opened, by which
 *	time the table might not be empty, even though it was when the index was
 *	first initialized (at the very least, it might contain dead tuples from
 *	the rolled-back (sub)transaction).  The index would then be marked as
 *	invalid, and it would no longer enforce uniqueness.
 *
 *	So we make it look as though the index was initialized at the same time as
 *	the table's storage was created.  That's OK, because the index matches the
 *	table's storage: either the table was empty, in which case the index is
 *	valid, and any entries later added to it by a (sub)transaction that rolls
 *	back are harmless, as they would be for any other index, or the table was
 *	not empty, in which case the index is invalid until it is rebuilt.
 *
 *	If the table has not been initialized yet, there is nothing to do here.
 *	The index's storage is dealt with when the table is initialized (see
 *	gtr_tie_indexes_to_heap_storage()).
 */
static void
gtr_tie_index_to_heap_storage(Relation indexRelation, bool new_entry)
{
	GtrStorageEntry *heap_storage;
	GtrStorageEntry *index_storage;
	SubTransactionId subid;

	heap_storage = gtr_find_storage(indexRelation->rd_index->indrelid);
	if (heap_storage == NULL)
		return;

	index_storage = FIND_STORAGE_ENTRY(indexRelation->rd_locator);
	Assert(index_storage != NULL);

	/* Update the physical storage's pending deletion, and our record of it */
	RelationMatchStorageLifetime(indexRelation->rd_locator,
								 heap_storage->rlocator);
	subid = heap_storage->created_subid;
	index_storage->created_subid = subid;

	/*
	 * If the index is new to us, its entry must last for as long as its
	 * storage.  Otherwise, leave the entry alone, since it already existed
	 * when the table's storage was created (e.g., by reopening the table
	 * after a DISCARD).
	 */
	if (new_entry)
	{
		GtrEntry   *gtr_entry = FIND_GTR_ENTRY(RelationGetRelid(indexRelation));

		Assert(gtr_entry != NULL && gtr_entry->history.prev == NULL);
		gtr_entry->created_subid = subid;
		gtr_entry->history.subid = subid;
	}
}

/*
 * gtr_tie_indexes_to_heap_storage
 *
 *	Having just created storage for a table, make the storage of any of its
 *	indexes that already have some last for as long as the table's does.
 *
 *	This is the opposite case to gtr_tie_index_to_heap_storage().  It happens
 *	if an index is opened before its table (e.g., by pg_relation_size()).  If
 *	the current (sub)transaction rolls back, the table's storage will be
 *	deleted, and new storage will be created for it when it is next opened.
 *	The index's storage must not survive that, since any entries added to it
 *	by this (sub)transaction would then point to unrelated rows.
 *
 *	The table had no storage before now, so the indexes are all still empty,
 *	and nothing is lost if their storage is deleted.
 */
static void
gtr_tie_indexes_to_heap_storage(Relation heapRelation)
{
	List	   *indexes;
	GtrStorageEntry *heap_storage;

	/* This reads pg_index, so do it before looking up any hash entries */
	indexes = RelationGetIndexList(heapRelation);

	heap_storage = FIND_STORAGE_ENTRY(heapRelation->rd_locator);
	Assert(heap_storage != NULL);

	foreach_oid(indexId, indexes)
	{
		GtrStorageEntry *index_storage = gtr_find_storage(indexId);

		if (index_storage == NULL ||
			index_storage->dropped_subid != InvalidSubTransactionId)
			continue;

		/* Update the pending deletion, and our record of it */
		RelationMatchStorageLifetime(index_storage->rlocator,
									 heap_storage->rlocator);
		index_storage->created_subid = heap_storage->created_subid;
		EOXactStorageListAdd(index_storage->rlocator);
	}

	list_free(indexes);
}

/*
 * gtr_any_leaf_index_invalid
 *
 *	Test whether any leaf index under a global temporary partitioned index is
 *	invalid in this session.  A leaf index that hasn't been initialized in this
 *	session yet will be marked invalid when it is, if its table has data (see
 *	InitGlobalTempRelation), so treat that as invalid too.
 */
static bool
gtr_any_leaf_index_invalid(Oid indexId)
{
	List	   *children = find_all_inheritors(indexId, NoLock, NULL);
	bool		result = false;

	foreach_oid(childId, children)
	{
		GtrInfo    *gtr_info;

		if (get_rel_relkind(childId) != RELKIND_INDEX)
			continue;

		gtr_info = GetGlobalTempRelationInfo(childId);
		if (gtr_info != NULL)
		{
			if (!gtr_info->indisvalid)
			{
				result = true;
				break;
			}
			continue;
		}

		if (gtr_heap_has_data(IndexGetRelation(childId, false)))
		{
			result = true;
			break;
		}
	}
	list_free(children);

	return result;
}

/*
 * gtr_stats_are_valid
 *
 *	Test whether this session's column statistics for a global temporary
 *	relation (if any) are still valid.
 *
 *	When a session stores column statistics for a global temporary relation,
 *	it records the relation's number of attributes, and the attribute version
 *	of the last of those attributes (see SetGlobalTempRelationStatsVersion()).
 *	Altering the type of a column increases the version of that attribute and
 *	all following attributes (see README.attver.md), so if the version of
 *	that attribute changes, the type of one or more of the columns that the
 *	statistics might describe has changed.  The statistics might then be of
 *	the wrong type, so none of them may be used.  Adding columns does not
 *	change the versions of existing attributes, so it doesn't invalidate the
 *	statistics.
 *
 *	The current attribute version is taken from tupdesc, if provided,
 *	otherwise it is looked up in the syscache.
 */
static bool
gtr_stats_are_valid(GtrEntry *gtr_entry, TupleDesc tupdesc)
{
	GtrInfo    *gtr_info = &gtr_entry->history.info;
	AttrNumber	natts = gtr_info->stats_natts;
	XLogRecPtr	attversion;

	/* No statistics stored */
	if (natts == 0)
		return true;

	/* Stale statistics already deleted */
	if (natts == GTR_STATS_DELETED)
		return false;

	if (tupdesc != NULL)
	{
		if (tupdesc->natts < natts)
			return false;
		attversion = TupleDescAttr(tupdesc, natts - 1)->attversion;
	}
	else
	{
		HeapTuple	tuple;

		tuple = SearchSysCache2(ATTNUM,
								ObjectIdGetDatum(gtr_entry->relid),
								Int16GetDatum(natts));
		if (!HeapTupleIsValid(tuple))
			return false;
		attversion = ((Form_pg_attribute) GETSTRUCT(tuple))->attversion;
		ReleaseSysCache(tuple);
	}

	return attversion == gtr_info->stats_attversion;
}

/*
 * gtr_delete_column_statistics
 *
 *	Delete all of this session's column statistics for the specified global
 *	temporary relations from pg_global_temp_statistic.  Returns true if any
 *	rows were deleted.  This is transactional.
 *
 *	A session that has never used pg_global_temp_statistic has no rows to
 *	delete, so we skip opening it in that case.  Otherwise, opening it would
 *	needlessly create local storage for it.
 */
static bool
gtr_delete_column_statistics(List *relids)
{
	Oid			statrelid = GlobalTempStatisticRelationId;
	bool		tuples_deleted = false;
	Relation	statrel;

	if (FIND_GTR_ENTRY(statrelid) == NULL)
		return false;

	statrel = table_open(GlobalTempStatisticRelationId, RowExclusiveLock);

	foreach_oid(relid, relids)
	{
		ScanKeyData key[1];
		SysScanDesc scan;
		HeapTuple	tuple;

		ScanKeyInit(&key[0],
					Anum_pg_global_temp_statistic_starelid,
					BTEqualStrategyNumber, F_OIDEQ,
					ObjectIdGetDatum(relid));

		scan = systable_beginscan(statrel,
								  GlobalTempStatisticRelidAttnumInhIndexId,
								  true, NULL, 1, key);

		while (HeapTupleIsValid(tuple = systable_getnext(scan)))
		{
			CatalogTupleDelete(statrel, &tuple->t_self);
			tuples_deleted = true;
		}

		systable_endscan(scan);
	}

	table_close(statrel, RowExclusiveLock);

	return tuples_deleted;
}

/*
 * gtr_remove_dropped_statistics
 *
 *	Delete this session's column statistics for the relations in gtrs_dropped
 *	from pg_global_temp_statistic, and any extended statistics data that has
 *	been orphaned by those drops from pg_global_temp_statistic_ext_data.
 *
 *	When another backend drops a global temporary relation, it can only delete
 *	its own statistics for the relation, so every other session that has
 *	statistics for it must delete its own.  Otherwise, those rows would be
 *	left behind, and might be mistaken for statistics on a new relation that
 *	reuses the OID.
 */
static void
gtr_remove_dropped_statistics(void)
{
	Oid			extdatarelid = GlobalTempStatisticExtDataRelationId;
	int			orig_xact_flags = MyXactFlags;
	bool		tuples_deleted;

	tuples_deleted = gtr_delete_column_statistics(gtrs_dropped);

	/*
	 * pg_global_temp_statistic_ext_data has no column referring back to the
	 * relation, so we can't look up the rows for the dropped relations.
	 * Instead, scan the whole catalog, and delete any rows whose statistics
	 * object no longer exists.  This is not as expensive as it might seem,
	 * since this catalog only holds rows for statistics objects on global
	 * temporary tables that this session has analyzed.  This also tidies up
	 * rows for statistics objects dropped by other sessions (since another
	 * session cannot delete this session's rows), whether or not they were on
	 * one of the dropped relations.  The same applies to statistics objects
	 * that another session rebuilt with a new OID, as part of changing the
	 * type of a column.
	 */
	if (FIND_GTR_ENTRY(extdatarelid) != NULL)
	{
		Relation	statrel;
		SysScanDesc scan;
		HeapTuple	tuple;

		statrel = table_open(GlobalTempStatisticExtDataRelationId,
							 RowExclusiveLock);

		scan = systable_beginscan(statrel, InvalidOid, false, NULL, 0, NULL);

		while (HeapTupleIsValid(tuple = systable_getnext(scan)))
		{
			/* pg_global_temp_statistic_ext_data matches pg_statistic_ext_data */
			Form_pg_statistic_ext_data form;
			TransactionId xmax;

			form = (Form_pg_statistic_ext_data) GETSTRUCT(tuple);

			/*
			 * Skip any row already deleted by a transaction that we prepared.
			 * Otherwise, we would wait for that transaction to finish.
			 */
			if (!(tuple->t_data->t_infomask & HEAP_XMAX_INVALID))
			{
				xmax = HeapTupleHeaderGetUpdateXid(tuple->t_data);
				if (!TransactionIdIsCurrentTransactionId(xmax) &&
					TransactionIdIsInProgress(xmax))
					continue;
			}

			if (!SearchSysCacheExists1(STATEXTOID,
									   ObjectIdGetDatum(form->stxoid)))
			{
				CatalogTupleDelete(statrel, &tuple->t_self);
				tuples_deleted = true;
			}
		}

		systable_endscan(scan);

		table_close(statrel, RowExclusiveLock);
	}

	/* If we deleted anything, make the changes visible */
	if (tuples_deleted)
		CommandCounterIncrement();

	/*
	 * Opening the catalogs above marks the transaction as having accessed a
	 * temporary relation.  Undo that, if it wasn't already set on entry,
	 * otherwise PREPARE TRANSACTION would fail for this transaction, even if
	 * the user hadn't accessed any temporary relations.
	 */
	if ((orig_xact_flags & XACT_FLAGS_ACCESSEDTEMPNAMESPACE) == 0)
		MyXactFlags &= ~XACT_FLAGS_ACCESSEDTEMPNAMESPACE;
}

/*
 * gtr_remove_stale_statistics
 *
 *	Delete this session's stale column statistics for the specified global
 *	temporary relations, and mark them as deleted.
 *
 *	We don't record that the relations have no statistics, because if the
 *	current transaction is prepared, the statistics will still be visible to
 *	this session until it is committed, and will come back if it is rolled
 *	back.  They must continue to be ignored until the relation is next
 *	analyzed, when any that remain are deleted.
 *
 *	This is transactional, and so may be undone by a (sub)rollback, in which
 *	case the recorded statistics versions are also restored, and the
 *	relations are queued to be rechecked (see gtr_info_restored()).  Until
 *	then, the stale statistics are ignored (see
 *	GlobalTempRelationStatsAreValid()).
 *
 *	This is skipped in parallel mode, where we cannot write to the catalogs.
 *	The stale statistics are then left in place, and ignored, until the
 *	relation is next analyzed or dropped.
 */
static void
gtr_remove_stale_statistics(List *relids)
{
	int			orig_xact_flags = MyXactFlags;

	if (IsInParallelMode())
		return;

	if (gtr_delete_column_statistics(relids))
		CommandCounterIncrement();

	foreach_oid(relid, relids)
	{
		GtrEntry   *gtr_entry = FIND_GTR_ENTRY(relid);
		GtrInfo    *gtr_info;

		if (gtr_entry == NULL)
			continue;

		gtr_info = gtr_get_info_for_update(gtr_entry);
		gtr_info->stats_natts = GTR_STATS_DELETED;
		gtr_info->stats_attversion = InvalidXLogRecPtr;
		gtr_entry->stats_state = GTR_STATS_STALE;
	}

	/* See gtr_remove_dropped_statistics() */
	if ((orig_xact_flags & XACT_FLAGS_ACCESSEDTEMPNAMESPACE) == 0)
		MyXactFlags &= ~XACT_FLAGS_ACCESSEDTEMPNAMESPACE;
}

/*
 * TrackGlobalTempRelationStorage
 *
 *	Track about-to-be-created or scheduled-to-be-deleted storage for a global
 *	temporary relation, and arrange for all storage created to be deleted on
 *	backend exit.
 *
 *	The creation or deletion of storage is transactional, and is undone if the
 *	(sub)transaction rolls back.
 *
 *	This is called for global temporary relations whenever storage is created
 *	using RelationCreateStorage() or deleted using RelationDropStorage().
 */
void
TrackGlobalTempRelationStorage(Oid relid, RelFileLocator rlocator,
							   ProcNumber backend, bool create)
{
	GtrStorageEntry *storage_entry;

	if (create)
	{
		SMgrRelation srel;

		/* Initialize the storage table, if necessary */
		gtr_init_storage_table();

		/* Should not already be tracking the storage */
		if (FIND_STORAGE_ENTRY(rlocator) != NULL)
			elog(ERROR, "storage already exists for relation %u", relid);

		/*
		 * We're about to create storage for a global temporary relation.
		 * First, check if storage already exists and if so, delete it --- can
		 * happen if a previous backend with the same ProcNumber crashed, and
		 * RemovePgTempFiles() didn't delete it.  The old storage is deleted
		 * non-transactionally, so this is never rolled back.
		 */
		srel = smgropen(rlocator, backend);
		if (smgrexists(srel, MAIN_FORKNUM))
			smgrdounlinkall(&srel, 1, false);
		smgrclose(srel);

		/*
		 * Insert an entry to track the storage, marked as created in the
		 * current subtransaction.  Nothing here can fail after the entry has
		 * been inserted, so it is never left partly filled in.
		 */
		storage_entry = hash_search(gtr_storage, &rlocator, HASH_ENTER, NULL);
		storage_entry->owner.relid = relid;
		storage_entry->owner.subid = InvalidSubTransactionId;
		storage_entry->owner.prev = NULL;
		storage_entry->is_nonempty = false;
		storage_entry->created_subid = GetCurrentSubTransactionId();
		storage_entry->dropped_subid = InvalidSubTransactionId;
	}
	else
	{
		/*
		 * Mark the storage as deleted in the current subtransaction.
		 *
		 * If we have no record of the storage, it was never created, and
		 * there is nothing to do.  This happens when REINDEX moves an index
		 * to a new tablespace: reindex_index() explicitly drops the index's
		 * old storage, and then RelationSetNewRelfilenumber() drops the
		 * storage at the relation's new tablespace and old relfilenumber,
		 * which doesn't exist.
		 */
		storage_entry = FIND_STORAGE_ENTRY(rlocator);
		if (storage_entry == NULL)
			return;

		storage_entry->dropped_subid = GetCurrentSubTransactionId();
	}

	/* Flag the storage for eoxact cleanup */
	EOXactStorageListAdd(rlocator);
}

/*
 * SetGlobalTempRelationStorageNonEmpty
 *
 *	Update the "non-empty" state of a global temporary relation's storage.
 */
void
SetGlobalTempRelationStorageNonEmpty(RelFileLocator rlocator,
									 bool is_nonempty)
{
	GtrStorageEntry *storage_entry;
	GtrEntry   *gtr_entry;

	/*
	 * Update the storage entry.  Since this is called from the storage
	 * manager, which cannot distinguish a local temporary relation from a
	 * global temporary relation, ignore any storage we're not tracking.
	 */
	storage_entry = FIND_STORAGE_ENTRY(rlocator);
	if (storage_entry == NULL)
		return;

	storage_entry->is_nonempty = is_nonempty;

	/* Update the "has data" state of the relation using this storage */
	gtr_entry = FIND_GTR_ENTRY(storage_entry->owner.relid);
	if (gtr_entry != NULL)
	{
		gtr_update_has_data(gtr_entry);
		gtr_fixup_relfrozenxids(gtr_entry, true);
	}
}

/*
 * ReassignGlobalTempRelationStorage
 *
 *	Reassign global temporary relation storage to a different relation.  This
 *	is needed for operations such as REPACK, that rewrite a relation's
 *	contents by building a transient relation and then swapping its storage
 *	with the original relation.  The new storage must be recorded as
 *	belonging to the original relation, otherwise it would be deleted when the
 *	transient relation is dropped, and the original relation could not be
 *	reinitialized using it.
 *
 *	Note: there is no way to undo this reassignment on rollback, so the
 *	original storage is not reassigned to the transient relation, since that
 *	would leave it in an invalid state after rollback.  This isn't a problem
 *	for the new storage, since that is dropped on rollback.  Thus, as with
 *	TRUNCATE, both the old and new storage temporarily belong to the original
 *	relation.  On commit, the old storage is dropped, and the relation is left
 *	pointing to the new storage, and on rollback, the new storage is dropped,
 *	and the relation reverts to the old storage.
 */
void
ReassignGlobalTempRelationStorage(RelFileLocator rlocator, Oid newRelid)
{
	GtrStorageEntry *storage_entry;

	/* Must already be tracking the storage */
	storage_entry = FIND_STORAGE_ENTRY(rlocator);
	if (storage_entry == NULL)
		elog(ERROR, "could not find global temporary relation storage {spcOid: %u, dbOid: %u, relNumber: %u}",
			 rlocator.spcOid, rlocator.dbOid, rlocator.relNumber);

	/* It must have been created in this transaction */
	Assert(storage_entry->created_subid != InvalidSubTransactionId);

	storage_entry->owner.relid = newRelid;
}

/*
 * TransferGlobalTempRelationStorage
 *
 *	Transfer storage that was scheduled for deletion to a new relation.  This
 *	is needed when ALTER TABLE drops and recreates an index, but the new index
 *	reuses the storage of the old one, rather than being rebuilt.  The storage
 *	is no longer to be deleted, and must be recorded as belonging to the new
 *	index, otherwise it would be forgotten on commit, and the new index would
 *	be reinitialized as an empty index, when it is next opened.
 *
 *	The storage may have existed before the current transaction, so this is
 *	transactional --- on rollback, it reverts to the original relation.
 *
 *	The caller is responsible for canceling the pending deletion of the
 *	physical storage (see RelationPreserveStorage()).
 */
void
TransferGlobalTempRelationStorage(RelFileLocator rlocator, Oid newRelid)
{
	SubTransactionId mySubid = GetCurrentSubTransactionId();
	GtrStorageEntry *storage_entry;

	/* Must already be tracking the storage */
	storage_entry = FIND_STORAGE_ENTRY(rlocator);
	if (storage_entry == NULL)
		elog(ERROR, "could not find global temporary relation storage {spcOid: %u, dbOid: %u, relNumber: %u}",
			 rlocator.spcOid, rlocator.dbOid, rlocator.relNumber);

	/* Its previous owner must have been dropped by the current command */
	Assert(storage_entry->dropped_subid == mySubid);

	/* Save the previous owner, if not already done in this subtransaction */
	if (storage_entry->owner.subid != mySubid)
	{
		GtrStorageOwner *prev;

		prev = MemoryContextAlloc(TopTransactionContext,
								  sizeof(GtrStorageOwner));
		*prev = storage_entry->owner;

		storage_entry->owner.subid = mySubid;
		storage_entry->owner.prev = prev;
	}
	storage_entry->owner.relid = newRelid;

	/* It's no longer going to be deleted */
	storage_entry->dropped_subid = InvalidSubTransactionId;

	/* Flag the storage for eoxact cleanup */
	EOXactStorageListAdd(rlocator);
}

/*
 * InitGlobalTempRelation
 *
 *	Initialize a global temporary relation for use in this backend, if we
 *	haven't already done so.
 *
 *	Note that the first time this is called for a non-partitioned table,
 *	storage is created for the table, but since it is initially empty, this
 *	does not cause the table to be treated as having data (it will not, for
 *	example, prevent other sessions using ALTER TABLE).
 *
 *	NB: this processing must be idempotent, because it is called both when
 *	opening a global temporary relation for the first time, and after a
 *	relcache invalidation.  The relation may have been created in this
 *	backend, or in some other backend.  Thus, it may or may not already have
 *	storage and/or usage records (the existence of one does not imply the
 *	other).
 */
void
InitGlobalTempRelation(Relation relation)
{
	GtrEntry   *gtr_entry;
	GtrStorageEntry *storage_entry;
	bool		transactional;
	bool		new_entry;
	bool		new_heap_storage = false;
	bool		new_index_storage = false;
	bool		new_index_invalid = false;

	/*
	 * Cannot create storage during parallel operation.  Checks in the planner
	 * should prevent this happening directly from core code during query
	 * execution, but some SQL-callable functions, such as pg_table_size(),
	 * may open global temporary relations from parallel workers.  In that
	 * case, if the relation hasn't already been initialized, we leave it
	 * uninitialized, with no storage or usage records, and error out if such
	 * a function actually attempts to read from the relation.  This may also
	 * happen in the parallel leader, in which case rd_gtrinit remains false,
	 * and we try again the next time that the relation is opened.
	 */
	if (IsInParallelMode() || IsParallelWorker())
		return;

	/*
	 * Normally, initializing a relation in this session is transactional, and
	 * is undone if the (sub)transaction rolls back.  However, a sequence
	 * created by another session that is being initialized for the first time
	 * in this session is initialized non-transactionally, so that, as with a
	 * permanent sequence, values obtained from it are not reissued after
	 * rollback.  If we already know about the sequence (e.g., DISCARD or
	 * rollback of TRUNCATE ... RESTART IDENTITY in this transaction removed
	 * its storage), its reinitialization is transactional, so that it is
	 * undone if the operation that removed its storage is.
	 */
	new_entry = (FIND_GTR_ENTRY(relation->rd_id) == NULL);
	transactional = !(relation->rd_rel->relkind == RELKIND_SEQUENCE &&
					  new_entry);

	/* Delete any storage left behind by a relation that no longer exists */
	gtr_forget_stale_storage(relation);

	/*
	 * Create storage for the relation, if it has none.  Relations created in
	 * this backend will already have storage, but relations created in other
	 * backends won't, when we see them for the first time.
	 */
	if (!RELKIND_HAS_STORAGE(relation->rd_rel->relkind))
		storage_entry = NULL;
	else if ((storage_entry = FIND_STORAGE_ENTRY(relation->rd_locator)) != NULL)
	{
		/*
		 * The storage should belong to this relation.  It might not, if this
		 * session assigned new storage to another global temporary relation
		 * (e.g., by DISCARD or REINDEX) without checking pg_class, and after
		 * OID wraparound it happened to get the same relfilenumber as this
		 * relation's default relfilenode.  This should be extremely rare, but
		 * if it does happen, we cannot proceed, since the two relations would
		 * share storage.
		 *
		 * The exception is a transient relation that a rewrite (e.g., REPACK)
		 * has swapped storage with (see ReassignGlobalTempRelationStorage()).
		 * The original relation's old storage is now used by the transient
		 * relation, but remains recorded as belonging to the original
		 * relation, which is no longer using it.  That's OK, provided that
		 * the storage isn't about to be dropped.
		 */
		if (storage_entry->owner.relid != relation->rd_id &&
			(storage_entry->dropped_subid != InvalidSubTransactionId ||
			 gtr_relation_uses_storage(storage_entry->owner.relid,
									   relation->rd_locator)))
			ereport(ERROR,
					errcode(ERRCODE_OBJECT_IN_USE),
					errmsg("could not initialize global temporary relation \"%s\"",
						   RelationGetRelationName(relation)),
					errdetail("Its storage is already in use by relation with OID %u in this session.",
							  storage_entry->owner.relid),
					errhint("Run DISCARD TEMP, or start a new session, and try again."));
	}
	else
	{
		/* Create (and track) storage for the relation */
		if (RELKIND_HAS_TABLE_AM(relation->rd_rel->relkind))
		{
			table_relation_set_new_filelocator(relation,
											   &relation->rd_locator,
											   relation->rd_rel->relpersistence,
											   &relation->rd_rel->relfrozenxid,
											   &relation->rd_rel->relminmxid);
			new_heap_storage = true;
		}
		else
			RelationCreateStorage(relation->rd_id,
								  relation->rd_locator,
								  relation->rd_rel->relpersistence,
								  true);

		/*
		 * Register the relation's ON COMMIT action, if it's DELETE ROWS (may
		 * be NONE, PRESERVE ROWS, or DELETE ROWS, but mustn't be DROP).
		 */
		Assert(relation->rd_rel->reloncommit == RELONCOMMIT_NONE ||
			   relation->rd_rel->reloncommit == RELONCOMMIT_PRESERVE_ROWS ||
			   relation->rd_rel->reloncommit == RELONCOMMIT_DELETE_ROWS);

		if (relation->rd_rel->reloncommit == RELONCOMMIT_DELETE_ROWS)
		{
			/*
			 * If the relation is reinitialized after DISCARD in the same
			 * transaction, this adds a second entry alongside the one that
			 * DISCARD marked for deletion.  The old entry is removed at
			 * commit, or the new one is removed on rollback, so at most one
			 * survives.  remove_on_commit_action() marks all live entries, so
			 * a repeated DISCARD handles this too.
			 */
			register_on_commit_action(relation->rd_id, ONCOMMIT_DELETE_ROWS);
		}

		/*
		 * If it's an index, build an empty index in the main fork.
		 *
		 * If the table is not empty (can happen if another session added the
		 * index after we populated the table), then mark it as invalid and
		 * not ready for inserts.  The user will need to do a REINDEX to
		 * populate the index.
		 *
		 * Note that this check for a non-empty table, using the state of its
		 * storage in this session, might give a false positive, if the table
		 * contains deleted tuples, which would force an unnecessary reindex,
		 * but it doesn't seem worth the effort to do a more thorough check.
		 * We deliberately don't open the table here, since that would mean
		 * locking it while holding a lock on the index, reversing the usual
		 * table-then-index lock order.
		 */
		if (relation->rd_rel->relkind == RELKIND_INDEX)
		{
			relation->rd_indam->ambuildempty(relation, MAIN_FORKNUM);
			new_index_storage = true;

			if (gtr_heap_has_data(relation->rd_index->indrelid))
			{
				/*
				 * This can only be an index that we haven't seen before,
				 * since otherwise its storage would last for as long as the
				 * table's (see gtr_tie_index_to_heap_storage()).
				 */
				Assert(new_entry);

				relation->rd_index->indisvalid = false;
				relation->rd_index->indisready = false;
				new_index_invalid = true;
			}
		}

		/* If it's a sequence, fill it with its initial state */
		if (relation->rd_rel->relkind == RELKIND_SEQUENCE)
			InitGlobalTempSequence(relation);
	}

	/*
	 * If it's a partitioned index, its validity in this session is derived:
	 * it is valid if it is valid in pg_index (i.e., it has a complete set of
	 * child indexes), and none of its leaf indexes is invalid in this
	 * session, or will be, when it is initialized.  Recompute it every time
	 * the relcache entry is (re)built, since it may have changed due to
	 * changes in other sessions (completing the set of child indexes), or in
	 * this session (an invalid leaf index being initialized or rebuilt),
	 * which invalidate this relcache entry.
	 */
	if (relation->rd_rel->relkind == RELKIND_PARTITIONED_INDEX &&
		relation->rd_index != NULL)
	{
		bool		isvalid;
		GtrInfo    *gtr_info;

		isvalid = get_index_catalog_isvalid(RelationGetRelid(relation)) &&
			!gtr_any_leaf_index_invalid(RelationGetRelid(relation));

		relation->rd_index->indisvalid = isvalid;

		/*
		 * If we've seen it before, update its session-local information
		 * in-place.  This is a derived value, so it doesn't need to be
		 * transactional.
		 */
		gtr_info = GetGlobalTempRelationInfo(RelationGetRelid(relation));
		if (gtr_info != NULL)
			gtr_info->indisvalid = isvalid;
	}

	/* Track our use of the relation, if we haven't already done so */
	RegisterGlobalTempRelation(relation, transactional);

	/*
	 * If we marked an index as invalid, any partitioned index ancestors are
	 * then also invalid in this session.  This must not be done until the
	 * index's session-local information has been recorded, since it accesses
	 * the catalogs, which might process invalidation messages that cause the
	 * index's relcache entry to be rebuilt.
	 */
	if (new_index_invalid && relation->rd_rel->relispartition)
		GlobalTempIndexValidityChanged(RelationGetRelid(relation));

	/*
	 * If we created storage for an index, make it last for as long as the
	 * table's storage.  This is done last, so that everything done above is
	 * rolled back, if there is an error part way through.  Likewise, if we
	 * created storage for a table, make the storage of any indexes that were
	 * initialized before it last for as long as it does.
	 */
	if (new_index_storage)
		gtr_tie_index_to_heap_storage(relation, new_entry);
	else if (new_heap_storage && relation->rd_rel->relhasindex)
		gtr_tie_indexes_to_heap_storage(relation);

	/*
	 * Similarly, if we're initializing a sequence non-transactionally, its
	 * storage must survive rollback too, now that it has been filled in.  If
	 * we failed before getting here, the storage is deleted on rollback, and
	 * we start again from scratch the next time that the sequence is opened.
	 */
	if (!transactional)
	{
		RelationPreserveStorage(relation->rd_locator, false);
		storage_entry = FIND_STORAGE_ENTRY(relation->rd_locator);
		Assert(storage_entry != NULL);
		storage_entry->created_subid = InvalidSubTransactionId;
	}

	/*
	 * Recheck the validity of this session's column statistics for the
	 * relation, since the relcache entry may have been rebuilt following a
	 * change to the type of one of its columns in another session (see
	 * GlobalTempRelationStatsAreValid()).
	 */
	gtr_entry = FIND_GTR_ENTRY(relation->rd_id);
	if (gtr_entry != NULL)
		gtr_entry->stats_state =
			gtr_stats_are_valid(gtr_entry, relation->rd_att) ?
			GTR_STATS_VALID : GTR_STATS_STALE;

	/*
	 * All done.  If we failed before getting here, we'll try again the next
	 * time that the relation is opened.
	 */
	relation->rd_gtrinit = true;
}

/*
 * GlobalTempIndexValidityChanged
 *
 *	Invalidate the relcache entries of all the partitioned index ancestors of
 *	a global temporary index whose validity in this session has changed, so
 *	that their validity in this session is recomputed (see
 *	InitGlobalTempRelation).  pg_index is not touched.
 */
void
GlobalTempIndexValidityChanged(Oid indexId)
{
	List	   *ancestors = get_partition_ancestors(indexId);

	foreach_oid(ancestorId, ancestors)
		CacheInvalidateRelcacheByRelid(ancestorId);

	list_free(ancestors);
}

/*
 * RegisterGlobalTempRelation
 *
 *	Track a global temporary relation active in this session, if we haven't
 *	already done so.  The relation will be recorded as having data, if it has
 *	non-empty physical storage.
 *
 *	If transactional is true (the normal case), a new entry is recorded as
 *	created in the current subtransaction, and is removed if it rolls back.
 *	Otherwise, it is recorded as if it was created in an earlier transaction,
 *	and survives rollback (see InitGlobalTempRelation()).
 *
 *	NB: this processing must be idempotent, because it is called both when a
 *	global temporary relation is created in this session, and when one that
 *	was created by some other backend is opened for the first time, as well as
 *	after a relcache invalidation.
 */
void
RegisterGlobalTempRelation(Relation relation, bool transactional)
{
	Oid			relid = relation->rd_id;
	GtrEntry   *gtr_entry;
	bool		found;

	/* Find or create a GTR entry for the relation */
	gtr_init_entry_table();
	gtr_entry = hash_search(gtr_entries, &relid, HASH_ENTER, &found);

	/*
	 * For a new entry, fill out the session-local relation information, with
	 * initial values taken from the pg_class tuple.
	 */
	if (!found)
	{
		GtrInfo    *gtr_info = &gtr_entry->history.info;

		gtr_entry->relkind = relation->rd_rel->relkind;
		gtr_entry->has_data = false;
		gtr_entry->clear_pending = false;
		gtr_entry->stats_state = GTR_STATS_VALID;
		COPY_PG_CLASS_GTR_INFO(relation->rd_rel, gtr_info);

		/*
		 * The relation's storage is initially empty, so set its frozen XIDs
		 * to invalid, so that it doesn't prevent datfrozenxid from advancing.
		 */
		gtr_info->relfrozenxid = InvalidTransactionId;
		gtr_info->relminmxid = InvalidMultiXactId;

		/* No column statistics yet */
		gtr_info->stats_natts = 0;
		gtr_info->stats_attversion = InvalidXLogRecPtr;

		/*
		 * When creating a new index locally, relation->rd_index will be NULL
		 * here.  Mark the index as valid and ready for now ---
		 * UpdateIndexRelation() will update it later, if it's not actually
		 * valid or ready (e.g., CREATE INDEX ... ON ONLY ...).  Otherwise,
		 * for an index created in another session,
		 * relation->rd_index->indisvalid and relation->rd_index->indisready
		 * will accurately reflect whether or not the index needs to be marked
		 * invalid/not-ready locally (if our instance of the index's table is
		 * not empty) --- see InitGlobalTempRelation().
		 */
		gtr_entry->history.info.indisvalid = (relation->rd_index == NULL ||
											  relation->rd_index->indisvalid);
		gtr_entry->history.info.indisready = (relation->rd_index == NULL ||
											  relation->rd_index->indisready);

		/*
		 * Record the entry as created in the current subtransaction, if this
		 * is transactional, and flag it for eoxact cleanup.
		 */
		gtr_entry->created_subid = transactional ?
			GetCurrentSubTransactionId() : InvalidSubTransactionId;
		gtr_entry->dropped_subid = InvalidSubTransactionId;

		gtr_entry->history.subid = gtr_entry->created_subid;
		gtr_entry->history.prev = NULL;

		if (transactional)
			EOXactListAdd(relid);

		/*
		 * If this backend's gtt_frozenxid and gtt_minmxid haven't been set
		 * yet (this is the first global temporary relation accessed in this
		 * session), then schedule them to be updated at the end of the
		 * transaction, to account for this relation.  If they have been set,
		 * it must have been from an earlier transaction, so this relation
		 * will not affect them.
		 */
		if (!TransactionIdIsValid(MyProc->gtt_frozenxid) ||
			!MultiXactIdIsValid(MyProc->gtt_minmxid))
			UpdateGlobalTempFrozenXids(false);
	}

	/*
	 * Update the entry's "has data" state (may have changed following a
	 * relcache invalidation).
	 */
	gtr_update_has_data(gtr_entry);
	gtr_fixup_relfrozenxids(gtr_entry, true);
}

/*
 * ForgetGlobalTempRelation
 *
 *	Forget a global temporary relation that we have dropped.  This is only
 *	used for relations dropped in this session; relations dropped in other
 *	sessions are handled by the invalidation code.
 */
void
ForgetGlobalTempRelation(Oid relid)
{
	GtrEntry   *gtr_entry;

	/*
	 * Mark the relation's usage as ending in the current subtransaction, and
	 * flag it for eoxact cleanup.
	 */
	gtr_entry = FIND_GTR_ENTRY(relid);
	if (gtr_entry == NULL)
		elog(ERROR, "cache lookup failed for global temp relation %u", relid);

	Assert(gtr_entry->dropped_subid == InvalidSubTransactionId);

	gtr_entry->dropped_subid = GetCurrentSubTransactionId();
	EOXactListAdd(relid);

	/* Schedule gtt_frozenxid and gtt_minmxid to be updated at end of xact */
	UpdateGlobalTempFrozenXids(false);
}

/*
 * GlobalTempRelationAssumeNewRelfilelocator
 *
 *	Called from RelationAssumeNewRelfilelocator() whenever any code modifies
 *	a global temporary relation's reltablespace or relfilenode.
 */
void
GlobalTempRelationAssumeNewRelfilelocator(Oid relid)
{
	GtrEntry   *gtr_entry = FIND_GTR_ENTRY(relid);

	/* Update the relation's "has data" state */
	if (gtr_entry != NULL)
	{
		gtr_update_has_data(gtr_entry);
		gtr_fixup_relfrozenxids(gtr_entry, true);

		/* Flag the entry for eoxact cleanup */
		EOXactListAdd(relid);
	}
}

/*
 * InvalidateGlobalTempRelation
 *
 *	Accept an invalidation message for a relation.
 *
 *	We are only interested in global temporary relations that we are currently
 *	using, but the relcache will call this for all invalidated relations, not
 *	just global temporary relations, since it has no way of knowing the
 *	difference for relations no longer in its cache.  We filter out the ones
 *	we're not interested in, and process them later in
 *	ProcessInvalidatedGlobalTempRelations().
 *
 *	For a whole-relcache invalidation, RelationCacheInvalidate() will invoke
 *	this with relid = InvalidOid.
 */
void
InvalidateGlobalTempRelation(Oid relid)
{
	MemoryContext oldcontext;

	/* Quick exit if we haven't used any global temporary relations */
	if (gtr_entries == NULL)
		return;

	/* Be sure any memory allocated for gtrs_invalidated is persistent */
	oldcontext = MemoryContextSwitchTo(TopMemoryContext);

	/*
	 * We can't do any DB access here, so just make a record of the
	 * invalidations that might be of interest to us (those for global
	 * temporary relations used in this session).  We don't care about global
	 * temporary relations that we haven't touched, or any other types of
	 * relations.
	 */
	if (OidIsValid(relid))
	{
		GtrEntry   *gtr_entry = FIND_GTR_ENTRY(relid);

		/* Invalidate rel if it's a global temp relation that we've used */
		if (gtr_entry != NULL)
		{
			gtr_entry->stats_state = GTR_STATS_UNKNOWN;
			gtrs_invalidated = list_append_unique_oid(gtrs_invalidated, relid);
		}
	}
	else
	{
		HASH_SEQ_STATUS status;
		GtrEntry   *gtr_entry;

		/* Invalidate all global temporary relations used locally */
		hash_seq_init(&status, gtr_entries);
		while ((gtr_entry = hash_seq_search(&status)) != NULL)
		{
			gtr_entry->stats_state = GTR_STATS_UNKNOWN;
			gtrs_invalidated = list_append_unique_oid(gtrs_invalidated,
													  gtr_entry->relid);
		}
	}

	MemoryContextSwitchTo(oldcontext);
}

/*
 * ProcessInvalidatedGlobalTempRelations
 *
 *	Process any invalidated global temporary relations, dealing with any that
 *	have been dropped by other backends.  Global temporary relations dropped by
 *	this backend need no additional processing, and are ignored.
 */
void
ProcessInvalidatedGlobalTempRelations(void)
{
	/*
	 * Scan the list of invalidated global temporary relations for any more
	 * relations dropped by other backends (may already have found some in a
	 * prior invocation).
	 *
	 * As we scan gtrs_invalidated, more invalidation messages may arrive and
	 * be added to the end of the list, so we need to be prepared for the list
	 * growing as we traverse it.
	 */
	if (gtrs_invalidated)
	{
		MemoryContext oldcontext;
		List	   *stale_relids = NIL;

		oldcontext = MemoryContextSwitchTo(TopMemoryContext);

		for (int i = 0; i < list_length(gtrs_invalidated); i++)
		{
			Oid			relid = list_nth_oid(gtrs_invalidated, i);
			GtrEntry   *gtr_entry;

			/* Ignore relations we've already found */
			if (list_member_oid(gtrs_dropped, relid))
				continue;

			/* Ignore relations we've already forgotten (dropped by us) */
			gtr_entry = FIND_GTR_ENTRY(relid);
			if (gtr_entry == NULL ||
				gtr_entry->dropped_subid != InvalidSubTransactionId)
				continue;

			/*
			 * If the relation still exists, check whether this session's
			 * column statistics for it have become stale (e.g., because
			 * another session changed the type of one of its columns).
			 */
			if (SearchSysCacheExists1(RELOID, ObjectIdGetDatum(relid)))
			{
				if (gtr_entry->history.info.stats_natts > 0 &&
					!gtr_stats_are_valid(gtr_entry, NULL))
				{
					gtr_entry->stats_state = GTR_STATS_STALE;
					stale_relids = lappend_oid(stale_relids, relid);
				}
				continue;
			}

			/* Relation dropped by another backend; add it to the list */
			gtrs_dropped = lappend_oid(gtrs_dropped, relid);

			/*
			 * Clear processed_dropped_subid; we have no longer processed all
			 * the dropped relations.
			 */
			processed_dropped_subid = InvalidSubTransactionId;
		}

		/* All invalidation messages processed; clear the list */
		list_free(gtrs_invalidated);
		gtrs_invalidated = NIL;

		MemoryContextSwitchTo(oldcontext);

		/* Delete any stale column statistics found */
		if (stale_relids != NIL)
		{
			gtr_remove_stale_statistics(stale_relids);
			list_free(stale_relids);
		}
	}

	/*
	 * Process any dropped relations, if we haven't done so already.  If the
	 * (sub)transaction is rolled back, this needs to be repeated, so we don't
	 * clear gtrs_dropped here (it is only cleared upon successful commit),
	 * but we do set processed_dropped_subid, so that we don't needlessly
	 * repeat this later in the same transaction.
	 */
	if (gtrs_dropped && processed_dropped_subid == InvalidSubTransactionId)
	{
		/*
		 * Delete and forget locally-created storage for dropped relations.
		 * This is done non-transactionally, since gtrs_dropped contains only
		 * relations dropped by other backends in committed transactions, so
		 * this is never rolled back.
		 */
		if (gtr_storage != NULL)
		{
			ProcNumber	backend;
			HASH_SEQ_STATUS status;
			GtrStorageEntry *storage_entry;

			backend = ProcNumberForTempRelations();
			hash_seq_init(&status, gtr_storage);
			while ((storage_entry = hash_seq_search(&status)) != NULL)
			{
				if (list_member_oid(gtrs_dropped, storage_entry->owner.relid))
				{
					SMgrRelation srel;

					srel = smgropen(storage_entry->rlocator, backend);
					smgrdounlinkall(&srel, 1, false);
					smgrclose(srel);

					(void) hash_search(gtr_storage, &storage_entry->rlocator,
									   HASH_REMOVE, NULL);
				}
			}
		}

		/*
		 * Remove all usage records and forget any ON COMMIT actions for the
		 * dropped relations.  The former is non-transactional, but the latter
		 * may be undone by a (sub)rollback.
		 */
		foreach_oid(relid, gtrs_dropped)
		{
			GtrEntry   *gtr_entry = FIND_GTR_ENTRY(relid);

			if (gtr_entry != NULL)
				gtr_remove_entry(gtr_entry);

			remove_on_commit_action(relid);
		}

		/*
		 * Delete this session's statistics for the dropped relations.  This
		 * is transactional, and so may also be undone by a (sub)rollback.
		 */
		gtr_remove_dropped_statistics();

		/* Schedule gtt_frozenxid and gtt_minmxid to be updated at end of xact */
		UpdateGlobalTempFrozenXids(false);

		/* All dropped relations have been processed, as of this subxact */
		processed_dropped_subid = GetCurrentSubTransactionId();
	}
}

/*
 * UpdateGlobalTempFrozenXids
 *
 *	Update this backend's gtt_frozenxid and gtt_minmxid values, setting them
 *	to the minimum relfrozenxid and relminmxid values over all global
 *	temporary tables that we have data in.
 *
 *	If "immediate" is true, the change takes place immediately, and cannot be
 *	rolled back.  This is only safe if none of the changes to any relation's
 *	frozen Xids can be rolled back, so really only VACUUM qualifies.
 *
 *	If "immediate" is false, the updates are deferred until the end of the main
 *	transaction.  This is required in cases where some or all of the changes made
 *	may be rolled back (e.g., a DROP that makes it seem as though
 *	gtt_frozenxid and/or gtt_minmxid can be advanced, only to be rolled back).
 *	Other backends must only see the final state that we commit.
 */
void
UpdateGlobalTempFrozenXids(bool immediate)
{
	if (immediate)
		/* Update gtt_frozenxid and gtt_minmxid immediately */
		gtr_update_global_temp_frozen_xids();
	else
		/* Flag gtt_frozenxid and gtt_minmxid to be updated at end of xact */
		update_global_temp_frozenxids = true;
}

/*
 * AtEOXact_GlobalTempRelation
 *
 *	Clean up storage records and GTR entries at main-transaction commit or
 *	abort.
 */
void
AtEOXact_GlobalTempRelation(bool isCommit)
{
	HASH_SEQ_STATUS status;
	GtrEntry   *gtr_entry;
	GtrStorageEntry *storage_entry;

	/*
	 * First, clean up storage records.  This must be done before the GTR
	 * entries are cleaned up, so that any storage whose creation is being
	 * rolled back is forgotten before the entries' has_data state is
	 * recomputed.
	 *
	 * Unless eoxact_storage_list[] overflowed, we only need to examine the
	 * entries listed in it.  Otherwise fall back on a hash_seq_search scan
	 * --- see similar code in AtEOXact_RelationCache().
	 */
	if (eoxact_storage_list_overflowed)
	{
		hash_seq_init(&status, gtr_storage);
		while ((storage_entry = hash_seq_search(&status)) != NULL)
			AtEOXact_CleanupStorage(storage_entry, isCommit);
	}
	else
	{
		for (int i = 0; i < eoxact_storage_list_len; i++)
		{
			storage_entry = FIND_STORAGE_ENTRY(eoxact_storage_list[i]);
			if (storage_entry)
				AtEOXact_CleanupStorage(storage_entry, isCommit);
		}
	}

	/* Now we're out of the transaction and can clear the list */
	eoxact_storage_list_len = 0;
	eoxact_storage_list_overflowed = false;

	/*
	 * Next, clean up the GTR entries.  This removes entries for relations
	 * that were dropped, or whose initialization was rolled back, restores
	 * any session-local information edited in an aborted transaction, and
	 * finalizes each entry's has_data state.
	 *
	 * As above, unless eoxact_list[] overflowed, we only need to examine the
	 * entries listed in it.
	 */
	if (eoxact_list_overflowed)
	{
		hash_seq_init(&status, gtr_entries);
		while ((gtr_entry = hash_seq_search(&status)) != NULL)
			AtEOXact_CleanupGtrEntry(gtr_entry, isCommit);
	}
	else
	{
		for (int i = 0; i < eoxact_list_len; i++)
		{
			gtr_entry = FIND_GTR_ENTRY(eoxact_list[i]);
			if (gtr_entry)
				AtEOXact_CleanupGtrEntry(gtr_entry, isCommit);
		}
	}

	/* Now we're out of the transaction and can clear the list */
	eoxact_list_len = 0;
	eoxact_list_overflowed = false;

	/*
	 * On commit, clear gtrs_dropped.  Otherwise keep it, so that dropped
	 * relations are processed in the next transaction.
	 */
	if (gtrs_dropped && isCommit)
	{
		list_free(gtrs_dropped);
		gtrs_dropped = NIL;
	}
	processed_dropped_subid = InvalidSubTransactionId;

	/*
	 * Are we committing a DISCARD GLOBAL TEMP?
	 *
	 * DiscardGlobalTempRelations() scheduled all storage for user-defined
	 * relations to be deleted, and by this point, all hash table entries for
	 * that storage will have been removed.  Now remove all relation
	 * information and usage records for those relations, if they still have
	 * no storage (they may have new storage, if they were reopened after the
	 * DISCARD).
	 */
	if (discard_subid != InvalidSubTransactionId && isCommit &&
		gtr_entries != NULL)
	{
		hash_seq_init(&status, gtr_entries);
		while ((gtr_entry = hash_seq_search(&status)) != NULL)
		{
			GtrInfo    *gtr_info = &gtr_entry->history.info;

			/* Skip relations that have storage (new or reopened relations) */
			if (RELKIND_HAS_STORAGE(gtr_entry->relkind))
			{
				RelFileLocator rlocator;

				if (gtr_info->reltablespace != 0)
					rlocator.spcOid = gtr_info->reltablespace;
				else
					rlocator.spcOid = MyDatabaseTableSpace;
				rlocator.dbOid = MyDatabaseId;
				rlocator.relNumber = gtr_info->relfilenode;

				if (FIND_STORAGE_ENTRY(rlocator) != NULL)
					continue;
			}

			/*
			 * Also skip relations with reltuples > 0.
			 *
			 * Since DiscardGlobalTempRelations() sets reltuples to 0, this
			 * can only happen if the relation was created or reopened after
			 * the DISCARD, and then analyzed.  Since it has no storage, it
			 * must be a partitioned relation, and the updated reltuples value
			 * is worth keeping.  Otherwise, if reltuples is 0 or -1 (the
			 * initial defaults), then we can safely remove the entry, since
			 * it serves no other useful purpose for a partitioned relation.
			 */
			if (gtr_info->reltuples > 0)
			{
				Assert(!RELKIND_HAS_STORAGE(gtr_entry->relkind));
				continue;
			}

			/*
			 * Remove its entry and usage record, forcing it to be
			 * reinitialized if it's reopened.  (Note that gtr_entry is not
			 * valid after it is removed.)
			 */
			gtr_remove_entry(gtr_entry);
		}

		/* Trigger a recompute of gtt_frozenxid and gtt_minmxid */
		update_global_temp_frozenxids = true;
	}
	discard_subid = InvalidSubTransactionId;

	/*
	 * Finally, update gtt_frozenxid and gtt_minmxid, if requested.  This is
	 * done on abort too, since they may have been lowered to cover a relation
	 * whose initialization has now been rolled back.
	 *
	 * Note that any GTR entries for dropped relations will have been removed
	 * by this point, and any changes that were rolled back will have been
	 * undone.
	 */
	if (update_global_temp_frozenxids)
		gtr_update_global_temp_frozen_xids();

	update_global_temp_frozenxids = false;
}

/*
 * AtEOSubXact_GlobalTempRelation
 *
 *	Clean up storage records and GTR entries at sub-transaction commit or
 *	abort.
 */
void
AtEOSubXact_GlobalTempRelation(bool isCommit, SubTransactionId mySubid,
							   SubTransactionId parentSubid)
{
	HASH_SEQ_STATUS status;
	GtrEntry   *gtr_entry;
	GtrStorageEntry *storage_entry;

	/*
	 * Clean up storage records first, then GTR entries, for the same reasons
	 * as in AtEOXact_GlobalTempRelation().
	 */
	if (eoxact_storage_list_overflowed)
	{
		hash_seq_init(&status, gtr_storage);
		while ((storage_entry = hash_seq_search(&status)) != NULL)
			AtEOSubXact_CleanupStorage(storage_entry, isCommit, mySubid,
									   parentSubid);
	}
	else
	{
		for (int i = 0; i < eoxact_storage_list_len; i++)
		{
			storage_entry = FIND_STORAGE_ENTRY(eoxact_storage_list[i]);
			if (storage_entry)
				AtEOSubXact_CleanupStorage(storage_entry, isCommit, mySubid,
										   parentSubid);
		}
	}

	if (eoxact_list_overflowed)
	{
		hash_seq_init(&status, gtr_entries);
		while ((gtr_entry = hash_seq_search(&status)) != NULL)
			AtEOSubXact_CleanupGtrEntry(gtr_entry, isCommit, mySubid,
										parentSubid);
	}
	else
	{
		for (int i = 0; i < eoxact_list_len; i++)
		{
			gtr_entry = FIND_GTR_ENTRY(eoxact_list[i]);
			if (gtr_entry)
				AtEOSubXact_CleanupGtrEntry(gtr_entry, isCommit, mySubid,
											parentSubid);
		}
	}

	/* Update processed_dropped_subid */
	if (processed_dropped_subid == mySubid)
	{
		if (isCommit)
			processed_dropped_subid = parentSubid;
		else
			processed_dropped_subid = InvalidSubTransactionId;
	}

	/* Update discard_subid */
	if (discard_subid == mySubid)
	{
		if (isCommit)
			discard_subid = parentSubid;
		else
			discard_subid = InvalidSubTransactionId;
	}

	/* Don't reset the lists; we still need more cleanup later */
}

/*
 * AtProcExit_GlobalTempRelation
 *
 *	Delete all local storage created for global temporary relations in this
 *	backend, and remove all records of this backend's data in them from the
 *	shared usage hash table.
 *
 *	This is called by ShutdownPostgres(), after aborting any transaction in
 *	progress, rather than using our own exit callbacks, so that it happens
 *	after all user-level cleanup.  In particular, the removal of any local
 *	temporary tables runs in a new transaction, which might need to use
 *	global temporary relations.
 *
 *	NOTE: Storage is deleted non-transactionally, and cannot be rolled back.
 *	This is fine at backend exit, but not for any other purposes.
 */
void
AtProcExit_GlobalTempRelation(void)
{
	HASH_SEQ_STATUS status;

	if (gtr_storage != NULL)
	{
		ProcNumber	backend = ProcNumberForTempRelations();
		GtrStorageEntry *storage_entry;

		hash_seq_init(&status, gtr_storage);
		while ((storage_entry = hash_seq_search(&status)) != NULL)
		{
			SMgrRelation srel;

			srel = smgropen(storage_entry->rlocator, backend);
			smgrdounlinkall(&srel, 1, false);
			smgrclose(srel);
		}
	}

	if (gtr_entries != NULL)
	{
		GtrEntry   *gtr_entry;

		hash_seq_init(&status, gtr_entries);
		while ((gtr_entry = hash_seq_search(&status)) != NULL)
			gtr_clear_has_data(gtr_entry);
	}
}

/*
 * GlobalTempRelationHasData
 *
 *	Test if this backend has data in the specified global temporary relation.
 *
 *	Note: Relations with empty physical storage are not counted as having
 *	data.  For example, a table that has been opened, but never written to, or
 *	a table that has been TRUNCATEd is not counted.
 */
bool
GlobalTempRelationHasData(Oid relid)
{
	GtrEntry   *gtr_entry = FIND_GTR_ENTRY(relid);

	return (gtr_entry != NULL && GTR_ENTRY_HAS_DATA(gtr_entry));
}

/*
 * OtherSessionHasGlobalTempData
 *
 *	Test if any other backend has data in the specified global temporary
 *	relation.  The caller should have an exclusive lock on the relation, or
 *	else the result could be quickly out-dated.
 *
 *	Note: Relations with empty physical storage are not counted as having
 *	data.  For example, a table that has been opened, but never written to, or
 *	a table that has been TRUNCATEd is not counted.
 */
bool
OtherSessionHasGlobalTempData(Oid relid)
{
	GtrEntry   *gtr_entry;
	bool		used_locally;
	GtrSharedUsageKey usage_key;
	GtrSharedUsageEntry *usage_entry;
	int			usage_count;

	gtr_init_usage_table();

	/*
	 * Are we counted in the shared usage table?  Note that this tests the raw
	 * has_data flag, ignoring any pending clear, since that is what the
	 * shared usage count reflects.
	 */
	gtr_entry = FIND_GTR_ENTRY(relid);
	used_locally = (gtr_entry != NULL && gtr_entry->has_data);

	/* Total usage count (including us) */
	usage_key.dbid = MyDatabaseId;
	usage_key.relid = relid;
	usage_entry = dshash_find(gtr_shared_usage, &usage_key, false);

	if (usage_entry)
	{
		usage_count = usage_entry->usage_count;
		Assert(usage_count > 0);
		dshash_release_lock(gtr_shared_usage, usage_entry);
	}
	else
		usage_count = 0;

	return used_locally ? (usage_count > 1) : (usage_count > 0);
}

/*
 * GetAllGlobalTempRelationsWithData
 *
 *	Returns a list of OIDs of all global temporary relations that any backend
 *	(including us) has data in, in the specified database (or all databases,
 *	if dbid is InvalidOid).
 *
 *	Note: Relations with empty physical storage are not counted as having
 *	data.  For example, a table that has been opened, but never written to, or
 *	a table that has been TRUNCATEd is not counted.
 *
 *	Note: The result may be almost immediately out-dated.
 */
List *
GetAllGlobalTempRelationsWithData(Oid dbid)
{
	List	   *rels_in_use = NIL;
	dshash_seq_status status;
	GtrSharedUsageEntry *usage_entry;

	gtr_init_usage_table();

	dshash_seq_init(&status, gtr_shared_usage, false);
	while ((usage_entry = dshash_seq_next(&status)) != NULL)
	{
		Assert(usage_entry->usage_count > 0);
		if (!OidIsValid(dbid) || usage_entry->key.dbid == dbid)
			rels_in_use = lappend_oid(rels_in_use, usage_entry->key.relid);
	}
	dshash_seq_term(&status);

	return rels_in_use;
}

/*
 * SetGlobalTempRelationStatsVersion
 *
 *	Record that this session is about to store column statistics for a global
 *	temporary relation in pg_global_temp_statistic, noting the current
 *	version of the relation's attributes, so that we can tell if they are
 *	later invalidated by another session changing the type of a column (see
 *	gtr_stats_are_valid()).  Another session cannot delete this session's
 *	statistics, so we must check for that ourselves.
 *
 *	The version is recorded for the relation as a whole, rather than for each
 *	attribute, so if any of the session's existing statistics for the
 *	relation are stale, they are all deleted first.  Otherwise, statistics
 *	for other columns that are not about to be overwritten would wrongly be
 *	treated as valid.
 *
 *	The recorded version is transactional, so it is undone, along with the
 *	statistics, by a (sub)rollback.
 */
void
SetGlobalTempRelationStatsVersion(Oid relid)
{
	GtrEntry   *gtr_entry = FIND_GTR_ENTRY(relid);
	GtrInfo    *gtr_info;
	AttrNumber	natts;
	XLogRecPtr	attversion;
	HeapTuple	tuple;

	/* The relation should be open, so it should have an entry */
	if (gtr_entry == NULL)
		elog(ERROR, "cache lookup failed for global temp relation %u", relid);

	/* Delete any stale statistics */
	if (!GlobalTempRelationStatsAreValid(relid))
	{
		if (gtr_delete_column_statistics(list_make1_oid(relid)))
			CommandCounterIncrement();
	}

	/* Get the current version of the relation's last attribute */
	tuple = SearchSysCache1(RELOID, ObjectIdGetDatum(relid));
	if (!HeapTupleIsValid(tuple))
		elog(ERROR, "cache lookup failed for relation %u", relid);
	natts = ((Form_pg_class) GETSTRUCT(tuple))->relnatts;
	ReleaseSysCache(tuple);

	if (natts > 0)
	{
		tuple = SearchSysCache2(ATTNUM,
								ObjectIdGetDatum(relid),
								Int16GetDatum(natts));
		if (!HeapTupleIsValid(tuple))
			elog(ERROR, "cache lookup failed for attribute %d of relation %u",
				 natts, relid);
		attversion = ((Form_pg_attribute) GETSTRUCT(tuple))->attversion;
		ReleaseSysCache(tuple);
	}
	else
		attversion = InvalidXLogRecPtr;

	/* Update the recorded version, if necessary */
	gtr_info = &gtr_entry->history.info;
	if (gtr_info->stats_natts != natts ||
		gtr_info->stats_attversion != attversion)
	{
		gtr_info = gtr_get_info_for_update(gtr_entry);
		gtr_info->stats_natts = natts;
		gtr_info->stats_attversion = attversion;
	}
	gtr_entry->stats_state = GTR_STATS_VALID;
}

/*
 * GlobalTempRelationStatsAreValid
 *
 *	Test whether this session's column statistics for a global temporary
 *	relation in pg_global_temp_statistic may be used.
 *
 *	This returns false if another session has changed the type of any column
 *	that the statistics might describe (see gtr_stats_are_valid()).  Such
 *	stale statistics are deleted at the start of the next command (see
 *	ProcessInvalidatedGlobalTempRelations()), but until then, they must be
 *	ignored, since the planner may read them in the same command that first
 *	sees the change.
 *
 *	The validity is checked whenever the relation's relcache entry is rebuilt
 *	(see InitGlobalTempRelation()), which happens when any column is altered,
 *	so this is normally just a hash table lookup.
 */
bool
GlobalTempRelationStatsAreValid(Oid relid)
{
	GtrEntry   *gtr_entry = FIND_GTR_ENTRY(relid);

	/* If we haven't used the relation, we have no statistics for it */
	if (gtr_entry == NULL)
		return true;

	if (gtr_entry->stats_state == GTR_STATS_UNKNOWN)
		gtr_entry->stats_state = gtr_stats_are_valid(gtr_entry, NULL) ?
			GTR_STATS_VALID : GTR_STATS_STALE;

	return gtr_entry->stats_state == GTR_STATS_VALID;
}

/*
 * GlobalTempRelationColumnTypeChanged
 *
 *	Called when this session changes the type of a column of a global
 *	temporary relation, increasing the version of attribute attnum and all
 *	following attributes to attversion.  The caller deletes this session's
 *	statistics for the altered column, so if this session's statistics for
 *	the relation were valid beforehand, update the recorded version to match,
 *	so that the statistics for the other columns continue to be used, as for
 *	other kinds of relation.
 */
void
GlobalTempRelationColumnTypeChanged(Oid relid, AttrNumber attnum,
									XLogRecPtr attversion)
{
	GtrEntry   *gtr_entry = FIND_GTR_ENTRY(relid);

	if (gtr_entry != NULL &&
		gtr_entry->history.info.stats_natts >= attnum)
	{
		GtrInfo    *gtr_info = gtr_get_info_for_update(gtr_entry);

		gtr_info->stats_attversion = attversion;
		gtr_entry->stats_state = GTR_STATS_UNKNOWN;
	}
}

/*
 * GetGlobalTempRelationInfo
 *
 *	Get the session-local information held about a global temporary relation
 *	used in the current session.  Returns NULL if the relation is not a global
 *	temporary relation, or it has been dropped, or it has not been used in the
 *	current session.
 */
GtrInfo *
GetGlobalTempRelationInfo(Oid relid)
{
	GtrEntry   *gtr_entry = FIND_GTR_ENTRY(relid);

	/* Reject unused and dropped global temporary relations */
	if (gtr_entry == NULL ||
		gtr_entry->dropped_subid != InvalidSubTransactionId)
		return NULL;

	/* Return its current session-local information */
	return &gtr_entry->history.info;
}

/*
 * GetGlobalTempRelationInfoForUpdate
 *
 *	Returns an updatable copy of the session-local information held for a
 *	global temporary relation used in the current session.  The return value
 *	is guaranteed to be non-NULL (it is an error to call this for anything
 *	other than a global temporary relation initialized in this session).
 *
 *	The caller may directly edit any fields of the returned struct.  Any edits
 *	made will be automatically saved/reverted on (sub)commit/rollback.
 */
GtrInfo *
GetGlobalTempRelationInfoForUpdate(Oid relid)
{
	GtrEntry   *gtr_entry = FIND_GTR_ENTRY(relid);

	/* Must have a GTR entry, and must not have been dropped */
	if (gtr_entry == NULL)
		elog(ERROR, "cache lookup failed for global temp relation %u", relid);
	if (gtr_entry->dropped_subid != InvalidSubTransactionId)
		elog(ERROR, "global temp relation %u has been dropped", relid);

	return gtr_get_info_for_update(gtr_entry);
}

/*
 * GetGlobalTempRelationInfoForInPlaceUpdate
 *
 *	Returns an in-place updatable copy of the session-local information held
 *	for a global temporary relation used in the current session.  The return
 *	value is guaranteed to be non-NULL (it is an error to call this for
 *	anything other than a global temporary relation initialized in this
 *	session).
 *
 *	The caller may directly edit any fields of the returned struct, but any
 *	edits made are non-transactional, like systable_inplace_update_*().
 */
GtrInfo *
GetGlobalTempRelationInfoForInPlaceUpdate(Oid relid)
{
	GtrInfo    *gtr_info;

	/* Just return the current relation info, without saving a copy */
	gtr_info = GetGlobalTempRelationInfo(relid);
	if (gtr_info == NULL)
		elog(ERROR, "cache lookup failed for global temp relation %u", relid);

	return gtr_info;
}

/*
 * GetEffectivePgClassTuple
 *
 *	Get the effective pg_class tuple for a relation.
 *
 *	This will fetch the pg_class tuple for the relation and then, if it's a
 *	global temporary relation used in this session, fetch the corresponding
 *	GtrInfo and use the values in it to override the corresponding values in
 *	the pg_class tuple.  Thus, the result represents the effective state of
 *	the relation in this session.
 *
 *	For a global temporary relation that has not yet been opened in this
 *	session, there will be no GtrInfo, and the pg_class tuple will be returned
 *	unchanged.
 *
 *	Returns NULL if the pg_class tuple could not be found.  Otherwise, the
 *	tuple returned should be freed with heap_freetuple().
 */
HeapTuple
GetEffectivePgClassTuple(Oid relid)
{
	HeapTuple	tuple = SearchSysCacheCopy1(RELOID, ObjectIdGetDatum(relid));

	if (HeapTupleIsValid(tuple))
	{
		Form_pg_class class_form = (Form_pg_class) GETSTRUCT(tuple);

		if (class_form->relpersistence == RELPERSISTENCE_GLOBAL_TEMP)
		{
			GtrInfo    *gtr_info = GetGlobalTempRelationInfo(relid);

			if (gtr_info != NULL)
				COPY_PG_CLASS_GTR_INFO(gtr_info, class_form);
		}
	}
	return tuple;
}

/*
 * GetEffectivePgIndexTuple
 *
 *	Get the effective pg_index tuple for an index relation.
 *
 *	This will fetch the pg_index tuple for the relation and then, if it's a
 *	global temporary relation used in this session, fetch the corresponding
 *	GtrInfo and use the values in it to override the corresponding values in
 *	the pg_index tuple.  Thus, the result represents the effective state of
 *	the index relation in this session.
 *
 *	For a global temporary index relation that has not yet been opened in this
 *	session, there will be no GtrInfo.  In that case, the result reflects the
 *	state that the index will have when it is opened: it will be marked as
 *	invalid and not ready, if this session has data in its table.
 *
 *	Returns NULL if the pg_index tuple could not be found.  Otherwise, the
 *	tuple returned should be freed with heap_freetuple().
 */
HeapTuple
GetEffectivePgIndexTuple(Oid indexrelid)
{
	HeapTuple	tuple;

	tuple = SearchSysCacheCopy1(INDEXRELID, ObjectIdGetDatum(indexrelid));
	if (HeapTupleIsValid(tuple))
	{
		Form_pg_index index_form = (Form_pg_index) GETSTRUCT(tuple);
		GtrEntry   *gtr_entry = FIND_GTR_ENTRY(indexrelid);

		if (gtr_entry != NULL &&
			gtr_entry->dropped_subid == InvalidSubTransactionId)
		{
			bool		catalog_isvalid = index_form->indisvalid;

			COPY_PG_INDEX_GTR_INFO(&gtr_entry->history.info, index_form);

			/*
			 * A partitioned index's validity in this session is derived from
			 * pg_index and its leaf indexes (see InitGlobalTempRelation), so
			 * compute it now, in case it has changed since its relcache entry
			 * was last built.
			 */
			if (gtr_entry->relkind == RELKIND_PARTITIONED_INDEX)
				index_form->indisvalid = catalog_isvalid &&
					!gtr_any_leaf_index_invalid(indexrelid);
		}
		else if (gtr_entry == NULL)
		{
			GtrEntry   *heap_entry = FIND_GTR_ENTRY(index_form->indrelid);

			/* Not opened yet, but we might have used its table */
			if (heap_entry == NULL)
				 /* nothing to do */ ;
			else if (heap_entry->relkind == RELKIND_PARTITIONED_TABLE)
			{
				if (index_form->indisvalid &&
					gtr_any_leaf_index_invalid(indexrelid))
					index_form->indisvalid = false;
			}
			else if (gtr_heap_has_data(index_form->indrelid))
			{
				index_form->indisvalid = false;
				index_form->indisready = false;
			}
		}
	}
	return tuple;
}

/*
 * DiscardGlobalTempRelations
 *
 *	DISCARD GLOBAL TEMP/TEMPORARY --- delete all relation information,
 *	storage, and usage records for all global temporary relations accessed in
 *	this backend, restoring the session to the state it had before any global
 *	temporary relations were opened.
 */
void
DiscardGlobalTempRelations(void)
{
	HASH_SEQ_STATUS status;
	GtrEntry   *gtr_entry;
	List	   *relids = NIL;

	/*
	 * This is a two stage process.  In the first stage (here), we remove all
	 * storage associated with global temporary relations, but we keep their
	 * relation information and usage records.  In the second stage (on main
	 * transaction commit), if the DISCARD survived without (sub)transaction
	 * rollback, the relation information and usage records are deleted.  This
	 * approach allows for rollback of the DISCARD and also reopening (and
	 * hence reinitialization) of relations in the same transaction, which
	 * then creates new storage and prevents the relation information and
	 * usage records from being discarded.
	 */
	if (gtr_entries == NULL)
		return;

	/*
	 * During recovery, global temporary relations are read-only, and so
	 * always empty, so there is nothing to discard (and we could not assign
	 * new relfilenumbers).
	 */
	if (RecoveryInProgress())
		return;

	/*
	 * Collect the OIDs of all the relations to discard, and process them in
	 * OID order, so that concurrent DISCARDs in different sessions lock the
	 * relations in a consistent order.  This also avoids modifying the hash
	 * table while scanning it, since opening a relation may process
	 * invalidation messages that remove other entries.
	 */
	hash_seq_init(&status, gtr_entries);
	while ((gtr_entry = hash_seq_search(&status)) != NULL)
	{
		/* Skip dropped relations */
		if (gtr_entry->dropped_subid == InvalidSubTransactionId)
			relids = lappend_oid(relids, gtr_entry->relid);
	}
	list_sort(relids, list_oid_cmp);

	foreach_oid(relid, relids)
	{
		Relation	rel;
		RelFileNumber newrelfilenumber;
		GtrInfo    *gtr_info;
		bool		validity_changed = false;

		/*
		 * Schedule the relation's current storage for deletion and allocate a
		 * new relfilenumber, but don't actually create new storage.  The new
		 * storage will be created if it is reopened.
		 *
		 * We only need RowExclusiveLock, to prevent the relation from being
		 * dropped or altered by another session.  DISCARD only touches this
		 * session's storage, so it does not need to block other sessions
		 * using the relation.  If the relation has been dropped concurrently,
		 * skip it; the invalidation code will clean it up.
		 */
		gtr_entry = FIND_GTR_ENTRY(relid);
		if (gtr_entry == NULL)
			continue;

		rel = try_relation_open(relid, RowExclusiveLock);
		if (rel == NULL)
			continue;

		/*
		 * As with TRUNCATE, we must not discard a relation that is in use by
		 * an open cursor, or by the query that called us, or that has pending
		 * trigger events.
		 */
		CheckTableNotInUse(rel, "DISCARD GLOBAL TEMP");

		if (RELKIND_HAS_STORAGE(rel->rd_rel->relkind))
		{
			newrelfilenumber =
				GetNewRelFileNumber(rel->rd_rel->reltablespace,
									NULL,
									rel->rd_rel->relpersistence);

			RelationDropStorage(rel);

			RelationAssumeNewRelfilelocator(rel);
		}
		else
			newrelfilenumber = 0;

		relation_close(rel, NoLock);

		/* Opening the relation may have processed invalidations */
		gtr_entry = FIND_GTR_ENTRY(relid);
		if (gtr_entry == NULL ||
			gtr_entry->dropped_subid != InvalidSubTransactionId)
			continue;

		/*
		 * Update the session-local information for the relation to point to
		 * the new storage, and reset all the other fields.
		 */
		gtr_info = gtr_get_info_for_update(gtr_entry);

		gtr_info->relfilenode = newrelfilenumber;
		gtr_info->relpages = 0;
		gtr_info->reltuples = 0;
		gtr_info->relallvisible = 0;
		gtr_info->relallfrozen = 0;
		gtr_info->relfrozenxid = InvalidTransactionId;
		gtr_info->relminmxid = InvalidMultiXactId;
		gtr_info->stats_natts = 0;
		gtr_info->stats_attversion = InvalidXLogRecPtr;
		gtr_entry->stats_state = GTR_STATS_VALID;

		/*
		 * An invalid index becomes valid, since its table is now empty (see
		 * InitGlobalTempRelation()).
		 */
		if (gtr_entry->relkind == RELKIND_INDEX &&
			!(gtr_info->indisvalid && gtr_info->indisready))
		{
			gtr_info->indisvalid = true;
			gtr_info->indisready = true;
			validity_changed = true;
		}

		/* The relation no longer has data (cleared at commit) */
		gtr_update_has_data(gtr_entry);

		/*
		 * Mark the relcache entry as invalid.  This will force a reload and
		 * reinitialize with the new storage, if it is reopened in the same
		 * transaction.  (If it is not reopened until after this transaction
		 * commits, the above information will have been deleted, along with
		 * the usage record, so it will reset back to its original default
		 * relfilenode for reinitialization.)
		 */
		RelationMarkInvalid(relid);

		/*
		 * If it's a global temporary catalog, flush its syscache entries,
		 * which no longer reflect its contents.  This only affects this
		 * session, so there's no need to notify other sessions.  If the
		 * DISCARD is rolled back, they will be flushed again (see
		 * gtr_info_restored()).
		 */
		gtr_flush_catalog_caches(gtr_entry);

		/* Forget its ON COMMIT action */
		remove_on_commit_action(relid);

		/* The validity of any partitioned index ancestors may have changed */
		if (validity_changed)
			GlobalTempIndexValidityChanged(relid);
	}

	list_free(relids);

	/*
	 * Make note of the subtransaction ID in which we did this, so we can
	 * track whether it survives to the end of the main transaction.
	 */
	if (discard_subid == InvalidSubTransactionId)
		discard_subid = GetCurrentSubTransactionId();
}

/*
 * pg_global_temp_relation_info
 *
 *	SQL-callable function to retrieve the session-local information about a
 *	global temporary relation used in this session.
 *
 *	Note: This only includes information overriding pg_class values, not the
 *	pg_index overrides.
 */
Datum
pg_global_temp_relation_info(PG_FUNCTION_ARGS)
{
	Oid			relid = PG_GETARG_OID(0);
	TupleDesc	tupdesc;
	GtrEntry   *gtr_entry;
	GtrInfo    *gtr_info;
	Datum		values[9];
	bool		nulls[9];

	if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
		elog(ERROR, "return type must be a row type");

	gtr_entry = FIND_GTR_ENTRY(relid);
	if (gtr_entry == NULL ||
		gtr_entry->dropped_subid != InvalidSubTransactionId)
		PG_RETURN_NULL();

	gtr_info = &gtr_entry->history.info;

	values[0] = ObjectIdGetDatum(gtr_info->relfilenode);
	values[1] = ObjectIdGetDatum(gtr_info->reltablespace);
	values[2] = Int32GetDatum(gtr_info->relpages);
	values[3] = Float4GetDatum(gtr_info->reltuples);
	values[4] = Int32GetDatum(gtr_info->relallvisible);
	values[5] = Int32GetDatum(gtr_info->relallfrozen);
	values[6] = TransactionIdGetDatum(gtr_info->relfrozenxid);
	values[7] = MultiXactIdGetDatum(gtr_info->relminmxid);
	values[8] = BoolGetDatum(GTR_ENTRY_HAS_DATA(gtr_entry));

	memset(nulls, 0, sizeof(nulls));

	PG_RETURN_DATUM(HeapTupleGetDatum(heap_form_tuple(tupdesc, values, nulls)));
}

/*
 * pg_global_temp_relations
 *
 *	SQL-callable function to retrieve the session-local information about all
 *	global temporary relations used in this session.
 *
 *	Note: This only includes information overriding pg_class values, not the
 *	pg_index overrides.
 */
Datum
pg_global_temp_relations(PG_FUNCTION_ARGS)
{
	ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;

	InitMaterializedSRF(fcinfo, 0);

	if (gtr_entries != NULL)
	{
		bool		nulls[10];
		HASH_SEQ_STATUS status;
		GtrEntry   *gtr_entry;

		/* All values are non-NULL for all rows */
		memset(nulls, 0, sizeof(nulls));

		/* Return (relid, gtr_info) for each relation */
		hash_seq_init(&status, gtr_entries);
		while ((gtr_entry = hash_seq_search(&status)) != NULL)
		{
			GtrInfo    *gtr_info = &gtr_entry->history.info;
			Datum		values[10];

			/* Ignore dropped relations */
			if (gtr_entry->dropped_subid != InvalidSubTransactionId)
				continue;

			values[0] = ObjectIdGetDatum(gtr_entry->relid);
			values[1] = ObjectIdGetDatum(gtr_info->relfilenode);
			values[2] = ObjectIdGetDatum(gtr_info->reltablespace);
			values[3] = Int32GetDatum(gtr_info->relpages);
			values[4] = Float4GetDatum(gtr_info->reltuples);
			values[5] = Int32GetDatum(gtr_info->relallvisible);
			values[6] = Int32GetDatum(gtr_info->relallfrozen);
			values[7] = TransactionIdGetDatum(gtr_info->relfrozenxid);
			values[8] = MultiXactIdGetDatum(gtr_info->relminmxid);
			values[9] = BoolGetDatum(GTR_ENTRY_HAS_DATA(gtr_entry));

			tuplestore_putvalues(rsinfo->setResult, rsinfo->setDesc,
								 values, nulls);
		}
	}
	return (Datum) 0;
}

/*
 * pg_global_temp_index_info
 *
 *	SQL-callable function to retrieve the effective validity of a global
 *	temporary index in this session.  Returns NULL if the relation is not a
 *	global temporary index.
 */
Datum
pg_global_temp_index_info(PG_FUNCTION_ARGS)
{
	Oid			indexrelid = PG_GETARG_OID(0);
	TupleDesc	tupdesc;
	GtrEntry   *gtr_entry;
	GtrInfo    *gtr_info;
	Datum		values[2];
	bool		nulls[2];

	if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
		elog(ERROR, "return type must be a row type");

	gtr_entry = FIND_GTR_ENTRY(indexrelid);
	if (gtr_entry != NULL)
	{
		if (gtr_entry->dropped_subid != InvalidSubTransactionId)
			PG_RETURN_NULL();

		if (gtr_entry->relkind != RELKIND_INDEX &&
			gtr_entry->relkind != RELKIND_PARTITIONED_INDEX)
			PG_RETURN_NULL();

		gtr_info = &gtr_entry->history.info;

		values[0] = BoolGetDatum(gtr_info->indisvalid);
		values[1] = BoolGetDatum(gtr_info->indisready);

		/*
		 * A partitioned index's local validity is derived (see
		 * GetEffectivePgIndexTuple)
		 */
		if (gtr_entry->relkind == RELKIND_PARTITIONED_INDEX)
			values[0] = BoolGetDatum(get_index_catalog_isvalid(indexrelid) &&
									 !gtr_any_leaf_index_invalid(indexrelid));
	}
	else
	{
		HeapTuple	tuple;
		Form_pg_index index_form;
		bool		heap_has_data;

		/*
		 * The index has not been initialized in this session yet.  Report the
		 * state it would have if it were initialized now: if our copy of its
		 * table already has data, it will be marked invalid and not ready
		 * (see InitGlobalTempRelation()); otherwise its pg_index values
		 * apply.  A partitioned index will be marked invalid if any of its
		 * leaf indexes is, or will be, invalid in this session.
		 */
		tuple = SearchSysCache1(INDEXRELID, ObjectIdGetDatum(indexrelid));
		if (!HeapTupleIsValid(tuple))
			PG_RETURN_NULL();

		if (get_rel_persistence(indexrelid) != RELPERSISTENCE_GLOBAL_TEMP)
		{
			ReleaseSysCache(tuple);
			PG_RETURN_NULL();
		}
		index_form = (Form_pg_index) GETSTRUCT(tuple);

		if (get_rel_relkind(indexrelid) == RELKIND_PARTITIONED_INDEX)
		{
			values[0] = BoolGetDatum(index_form->indisvalid &&
									 !gtr_any_leaf_index_invalid(indexrelid));
			values[1] = BoolGetDatum(index_form->indisready);
		}
		else
		{
			heap_has_data = GlobalTempRelationHasData(index_form->indrelid);

			values[0] = BoolGetDatum(index_form->indisvalid && !heap_has_data);
			values[1] = BoolGetDatum(index_form->indisready && !heap_has_data);
		}

		ReleaseSysCache(tuple);
	}

	memset(nulls, 0, sizeof(nulls));

	PG_RETURN_DATUM(HeapTupleGetDatum(heap_form_tuple(tupdesc, values, nulls)));
}
