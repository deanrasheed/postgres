/*-------------------------------------------------------------------------
 *
 * global_temp.h
 *	  Global temporary relation management.
 *
 * See also utils/gtrinfo.h, for the session-local information held about
 * global temporary relations.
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
#include "utils/gtrinfo.h"
#include "utils/rel.h"

extern void TrackGlobalTempRelationStorage(Oid relid, RelFileLocator rlocator,
										   ProcNumber backend, bool create);
extern void SetGlobalTempRelationStorageNonEmpty(RelFileLocator rlocator,
												 bool is_nonempty);
extern void ReassignGlobalTempRelationStorage(RelFileLocator rlocator,
											  Oid newRelid);
extern void InitGlobalTempRelation(Relation relation);
extern void RegisterGlobalTempRelation(Relation relation);
extern void ForgetGlobalTempRelation(Oid relid);
extern void GlobalTempRelationAssumeNewRelfilelocator(Oid relid);
extern void InvalidateGlobalTempRelation(Oid relid);
extern void ProcessInvalidatedGlobalTempRelations(void);
extern void UpdateGlobalTempFrozenXids(bool immediate);
extern void AtEOXact_GlobalTempRelation(bool isCommit);
extern void AtEOSubXact_GlobalTempRelation(bool isCommit,
										   SubTransactionId mySubid,
										   SubTransactionId parentSubid);
extern bool GlobalTempRelationHasData(Oid relid);
extern bool OtherSessionHasGlobalTempData(Oid relid);
extern List *GetAllGlobalTempRelationsWithData(Oid dbId);
extern void DiscardGlobalTempRelations(void);

/* Callbacks from utils/cache/gtrinfo.c */
extern void GlobalTempRelationEntryRemoved(GtrEntry *gtr_entry);
extern void GlobalTempRelationEntryEOXact(GtrEntry *gtr_entry, bool isCommit,
										  bool restored);
extern void GlobalTempRelationEntryRestored(GtrEntry *gtr_entry);

#endif							/* GLOBAL_TEMP_H */
