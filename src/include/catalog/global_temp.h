/*-------------------------------------------------------------------------
 *
 * global_temp.h
 *	  Global temporary relation management.
 *
 *
 * Copyright (c) 2026, PostgreSQL Global Development Group
 *
 * src/include/catalog/global_temp.h
 *
 *-------------------------------------------------------------------------
 */
#ifndef GLOBAL_TEMP_H
#define GLOBAL_TEMP_H

#include "storage/relfilelocator.h"
#include "utils/rel.h"

/*
 * GtrInfo
 *
 *	Structure holding information about a global temporary relation that is
 *	local to the current session.  These properties act as local overrides to
 *	the information stored in pg_class and pg_index, allowing it to vary
 *	between backends.
 */
typedef struct GtrInfo
{
	/* pg_class info */
	Oid			relfilenode;	/* the relation's physical storage file */
	Oid			reltablespace;	/* the relation's tablespace identifier */
	int32		relpages;		/* rel stats: number of blocks */
	float4		reltuples;		/* rel stats: number of tuples */
	int32		relallvisible;	/* rel stats: number of all-visible blocks */
	int32		relallfrozen;	/* rel stats: number of all-frozen blocks */
	TransactionId relfrozenxid; /* vac stats: all Xids < this are frozen */
	MultiXactId relminmxid;		/* vac stats: all multixacts are >= this */

	/* pg_index info */
	bool		indisvalid;		/* is the index valid in this session? */
	bool		indisready;		/* is the index ready for inserts? */

	/* column statistics info (see SetGlobalTempRelationStatsVersion()) */
	AttrNumber	stats_natts;	/* number of attributes when column stats were
								 * last stored, or 0 if there are none (or
								 * only stale ones that have been deleted) */
	XLogRecPtr	stats_attversion;	/* attversion of attribute stats_natts
									 * when column stats were last stored */
} GtrInfo;

/*
 * Copy all pg_class attributes that may be session-local for a global
 * temporary relation from "source" to "target", where the source and target
 * may be of type Form_pg_class or GtrInfo *.
 *
 * Beware of multiple evaluations of arguments!
 */
#define COPY_PG_CLASS_GTR_INFO(source, target) \
	do { \
		(target)->relfilenode = (source)->relfilenode; \
		(target)->reltablespace = (source)->reltablespace; \
		(target)->relpages = (source)->relpages; \
		(target)->reltuples = (source)->reltuples; \
		(target)->relallvisible = (source)->relallvisible; \
		(target)->relallfrozen = (source)->relallfrozen; \
		(target)->relfrozenxid = (source)->relfrozenxid; \
		(target)->relminmxid = (source)->relminmxid; \
	} while (0)

extern void TrackGlobalTempRelationStorage(Oid relid, RelFileLocator rlocator,
										   bool create);
extern void SetGlobalTempRelationStorageNonEmpty(RelFileLocator rlocator,
												 bool is_nonempty);
extern void TransferGlobalTempRelationStorage(RelFileLocator rlocator,
											  Oid newRelid);
extern void InitGlobalTempRelation(Relation relation);
extern void GlobalTempIndexValidityChanged(Oid indexId);
extern void RegisterGlobalTempRelation(Relation relation, bool transactional);
extern void ForgetGlobalTempRelation(Oid relid);
extern void GlobalTempRelationAssumeNewRelfilelocator(Oid relid);
extern void InvalidateGlobalTempRelation(Oid relid);
extern void ProcessInvalidatedGlobalTempRelations(void);
extern void LowerGlobalTempMinXids(TransactionId frozenxid,
								   MultiXactId minmxid,
								   TransactionId *min_frozenxid,
								   MultiXactId *min_minmxid);
extern void UpdateGlobalTempFrozenXids(void);
extern void AtEOXact_GlobalTempRelation(bool isCommit);
extern void AtEOSubXact_GlobalTempRelation(bool isCommit,
										   SubTransactionId mySubid,
										   SubTransactionId parentSubid);
extern void AtProcExit_GlobalTempRelation(void);
extern bool GlobalTempRelationHasData(Oid relid);
extern bool OtherSessionHasGlobalTempData(Oid relid);
extern List *GetAllGlobalTempRelationsWithData(Oid dbId);
extern void SetGlobalTempRelationStatsVersion(Oid relid);
extern bool GlobalTempRelationStatsAreValid(Oid relid);
extern void GlobalTempRelationColumnTypeChanged(Oid relid, AttrNumber attnum,
												XLogRecPtr attversion);
extern GtrInfo *GetGlobalTempRelationInfo(Oid relid);
extern GtrInfo *GetGlobalTempRelationInfoForUpdate(Oid relid);
extern GtrInfo *GetGlobalTempRelationInfoForInPlaceUpdate(Oid relid);
extern HeapTuple GetEffectivePgClassTuple(Oid relid);
extern HeapTuple GetEffectivePgIndexTuple(Oid indexrelid);
extern void DiscardGlobalTempRelations(void);

/*
 * GetEffectiveAttr
 *		Get the effective value in this session of a pg_class or pg_index
 *		attribute that may be session-local.
 *
 * "form" is a Form_pg_class or Form_pg_index, and gtr_info is a GtrInfo *, or
 * NULL if the relation is not a global temporary relation used in this
 * session.  If gtr_info is not NULL, the value in it takes precedence, and
 * form is not accessed.
 *
 * Beware of multiple evaluations of arguments!
 */
#define GetEffectiveAttr(form, gtr_info, attr) \
	((gtr_info) != NULL ? (gtr_info)->attr : (form)->attr)

/*
 * SetEffectiveAttr
 *		Set the effective value in this session of a pg_class or pg_index
 *		attribute that may be session-local.
 *
 * The arguments are the same as for GetEffectiveAttr(), except that gtr_info,
 * if not NULL, must have been obtained using
 * GetGlobalTempRelationInfoForUpdate() or
 * GetGlobalTempRelationInfoForInPlaceUpdate().  Only one of gtr_info and form
 * is updated.
 *
 * "dirty" is a bool *, which may be NULL.  If it is not NULL, *dirty is set to
 * true if the value actually changes, and is otherwise left alone.
 *
 * Beware of multiple evaluations of arguments!
 */
#define SetEffectiveAttr(form, gtr_info, attr, newval, dirty) \
	do { \
		if (GetEffectiveAttr(form, gtr_info, attr) != (newval)) \
		{ \
			bool	   *dirty_ = (dirty); \
			\
			if ((gtr_info) != NULL) \
				(gtr_info)->attr = (newval); \
			else \
				(form)->attr = (newval); \
			if (dirty_ != NULL) \
				*dirty_ = true; \
		} \
	} while (0)

#endif							/* GLOBAL_TEMP_H */
