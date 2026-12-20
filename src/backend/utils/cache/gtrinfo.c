/*-------------------------------------------------------------------------
 *
 * gtrinfo.c
 *	  Session-local information about global temporary relations.
 *
 * For each global temporary relation (GTR) initialized in this session, we
 * keep a GtrEntry holding a GtrInfo struct, whose values override the
 * corresponding values in the relation's pg_class and pg_index entries.
 * This allows things like the relation's relfilenode, statistics, frozen
 * XIDs, and index validity to differ between sessions.  Edits to this
 * information are transactional: a history of edits is kept, so that the
 * values in effect before a (sub)transaction can be restored if it is rolled
 * back.  This is similar in spirit to relmapper.c, which keeps relfilenumbers
 * for mapped catalogs outside pg_class.
 *
 * Here, "GTR" means any global temporary relation (table, index, TOAST
 * table, etc.), as opposed to "GTT", which the documentation uses to refer
 * to global temporary tables.
 *
 * The lifecycle of these entries (when they are created and dropped, and the
 * consequences for storage and cross-session usage tracking) is managed by
 * catalog/global_temp.c, which is called back when entries are removed or
 * restored at end of (sub)transaction.
 *
 * Copyright (c) 2026, PostgreSQL Global Development Group
 *
 * IDENTIFICATION
 *	  src/backend/utils/cache/gtrinfo.c
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "access/htup_details.h"
#include "access/xact.h"
#include "catalog/global_temp.h"
#include "catalog/pg_class.h"
#include "catalog/pg_index.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/fmgrprotos.h"
#include "utils/gtrinfo.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/syscache.h"
#include "utils/tuplestore.h"

/*
 * gtr_entries
 *
 *	Hash table tracking all global temporary relations that have been created
 *	or initialized in this backend.
 */
static HTAB *gtr_entries;

#define FIND_GTR_ENTRY(relid) \
	(gtr_entries == NULL ? NULL : \
	 hash_search(gtr_entries, &(relid), HASH_FIND, NULL))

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
 * GtrEntryLookup
 *
 *	Find the GtrEntry for a relation, returning NULL if there is none.
 */
GtrEntry *
GtrEntryLookup(Oid relid)
{
	return FIND_GTR_ENTRY(relid);
}

/*
 * GtrEntryEnter
 *
 *	Find or create the GtrEntry for a relation.  If a new entry is created,
 *	*found is set to false, and the caller must fill in all its fields.
 */
GtrEntry *
GtrEntryEnter(Oid relid, bool *found)
{
	gtr_init_entry_table();
	return hash_search(gtr_entries, &relid, HASH_ENTER, found);
}

/*
 * GtrEntryRemove
 *
 *	Remove a GtrEntry that is no longer needed from the hash table, letting
 *	global_temp.c remove any shared usage record that it has first.
 */
void
GtrEntryRemove(GtrEntry *gtr_entry)
{
	Oid			relid = gtr_entry->relid;

	GlobalTempRelationEntryRemoved(gtr_entry);
	(void) hash_search(gtr_entries, &relid, HASH_REMOVE, NULL);
}

/*
 * GtrEntryFlagForEOXact
 *
 *	Flag a GtrEntry as (possibly) needing end-of-transaction cleanup.
 */
void
GtrEntryFlagForEOXact(Oid relid)
{
	if (eoxact_list_len < MAX_EOXACT_LIST)
		eoxact_list[eoxact_list_len++] = relid;
	else
		eoxact_list_overflowed = true;
}

/*
 * GtrEntryTable
 *
 *	Return the hash table of all GtrEntry's, or NULL if there are none, for
 *	callers that need to scan all entries.
 */
HTAB *
GtrEntryTable(void)
{
	return gtr_entries;
}

/*
 * GtrEntryGetInfoForUpdate
 *
 *	Get an updatable copy of a GtrEntry's GtrInfo.  The returned struct can be
 *	directly edited, and any changes made will be automatically saved/reverted
 *	on (sub)commit/rollback.
 */
GtrInfo *
GtrEntryGetInfoForUpdate(GtrEntry *gtr_entry)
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
		GtrEntryFlagForEOXact(gtr_entry->relid);
	}
	return &gtr_entry->history.info;
}

/*
 * AtEOXact_CleanupGtrEntry
 *
 *	Clean up a single GtrEntry at main-transaction commit or abort.
 *
 *	NB: this processing must be idempotent, because GtrEntryFlagForEOXact()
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
		GtrEntryRemove(gtr_entry);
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
			Assert(prev != NULL);
			gtr_entry->history = *prev;
			restored = true;
		}
	}

	/*
	 * Let global_temp.c finalize the entry's "has data" state and frozen XIDs
	 * (rollback of e.g., REINDEX or DISCARD might change them, and a clear of
	 * has_data may have been deferred until now).
	 */
	GlobalTempRelationEntryEOXact(gtr_entry, isCommit, restored);
}

/*
 * AtEOSubXact_CleanupGtrEntry
 *
 *	Clean up a single GtrEntry at subtransaction commit or abort.
 *
 *	NB: this processing must be idempotent, because GtrEntryFlagForEOXact()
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
			GtrEntryRemove(gtr_entry);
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
			Assert(prev != NULL);
			gtr_entry->history = *prev;

			/* Subrollback (of e.g., REINDEX) might change "has data" */
			GlobalTempRelationEntryRestored(gtr_entry);
		}
	}
}

/*
 * AtEOXact_GtrInfo
 *
 *	Clean up GtrEntry's at main-transaction commit or abort.
 */
void
AtEOXact_GtrInfo(bool isCommit)
{
	GtrEntry   *gtr_entry;

	/*
	 * Unless the eoxact_list[] overflowed, we only need to examine the
	 * entries listed in it.  Otherwise fall back on a hash_seq_search scan
	 * --- see similar code in AtEOXact_RelationCache().
	 */
	if (eoxact_list_overflowed)
	{
		HASH_SEQ_STATUS status;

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
}

/*
 * AtEOSubXact_GtrInfo
 *
 *	Clean up GtrEntry's at sub-transaction commit or abort.
 */
void
AtEOSubXact_GtrInfo(bool isCommit, SubTransactionId mySubid,
					SubTransactionId parentSubid)
{
	GtrEntry   *gtr_entry;

	/* Same logic as in AtEOXact_GtrInfo() */
	if (eoxact_list_overflowed)
	{
		HASH_SEQ_STATUS status;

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

	/* Don't reset the list; we still need more cleanup later */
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
 *	other than an in-use global temporary relation).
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

	return GtrEntryGetInfoForUpdate(gtr_entry);
}

/*
 * GetGlobalTempRelationInfoForInPlaceUpdate
 *
 *	Returns an in-place updatable copy of the session-local information held
 *	for a global temporary relation used in the current session.  The return
 *	value is guaranteed to be non-NULL (it is an error to call this for
 *	anything other than an in-use global temporary relation).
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
 *	This will fetch the pg_class tuple for the relation and then, if it's an
 *	in-use global temporary relation, fetch the corresponding GtrInfo and use
 *	the values in it to override the corresponding values in the pg_class
 *	tuple.  Thus, the result represents the effective state of the relation in
 *	this session.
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
 *	This will fetch the pg_index tuple for the relation and then, if it's an
 *	in-use global temporary relation, fetch the corresponding GtrInfo and use
 *	the values in it to override the corresponding values in the pg_index
 *	tuple.  Thus, the result represents the effective state of the index
 *	relation in this session.
 *
 *	For a global temporary index relation that has not yet been opened in this
 *	session, there will be no GtrInfo, and the pg_index tuple will be returned
 *	unchanged.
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
		GtrInfo    *gtr_info = GetGlobalTempRelationInfo(indexrelid);

		if (gtr_info != NULL)
			COPY_PG_INDEX_GTR_INFO(gtr_info, index_form);
	}
	return tuple;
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
	values[8] = BoolGetDatum(GtrEntryHasData(gtr_entry));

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
			values[9] = BoolGetDatum(GtrEntryHasData(gtr_entry));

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
		 * apply.
		 */
		if (get_rel_persistence(indexrelid) != RELPERSISTENCE_GLOBAL_TEMP)
			PG_RETURN_NULL();

		tuple = SearchSysCache1(INDEXRELID, ObjectIdGetDatum(indexrelid));
		if (!HeapTupleIsValid(tuple))
			PG_RETURN_NULL();
		index_form = (Form_pg_index) GETSTRUCT(tuple);

		heap_has_data = GlobalTempRelationHasData(index_form->indrelid);

		values[0] = BoolGetDatum(index_form->indisvalid && !heap_has_data);
		values[1] = BoolGetDatum(index_form->indisready && !heap_has_data);

		ReleaseSysCache(tuple);
	}

	memset(nulls, 0, sizeof(nulls));

	PG_RETURN_DATUM(HeapTupleGetDatum(heap_form_tuple(tupdesc, values, nulls)));
}
