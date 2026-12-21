/*-------------------------------------------------------------------------
 *
 * pg_global_temp_statistic_ext_data.h
 *	  definition of the "global temporary extended statistics data" system
 *	  catalog (pg_global_temp_statistic_ext_data)
 *
 * This is a global temporary system catalog table storing session-specific
 * statistical data for extended statistics objects on global temporary
 * tables.
 *
 * Portions Copyright (c) 2026, PostgreSQL Global Development Group
 *
 * src/include/catalog/pg_global_temp_statistic_ext_data.h
 *
 * NOTES
 *	  The Catalog.pm module reads this file and derives schema
 *	  information.
 *
 *-------------------------------------------------------------------------
 */
#ifndef PG_GLOBAL_TEMP_STATISTIC_EXT_DATA_H
#define PG_GLOBAL_TEMP_STATISTIC_EXT_DATA_H

#include "catalog/genbki.h"
#include "catalog/pg_global_temp_statistic_ext_data_d.h"	/* IWYU pragma: export */

/* ----------------
 *		pg_global_temp_statistic_ext_data definition.  cpp turns this into
 *		typedef struct FormData_pg_global_temp_statistic_ext_data
 * ----------------
 */
BEGIN_CATALOG_STRUCT

/*
 * NB: The fields here must exactly match those in pg_statistic_ext_data.
 */
CATALOG(pg_global_temp_statistic_ext_data,8089,GlobalTempStatisticExtDataRelationId) BKI_GLOBAL_TEMP_RELATION
{
	Oid			stxoid BKI_LOOKUP(pg_statistic_ext);	/* statistics object
														 * this data is for */
	bool		stxdinherit;	/* true if inheritance children are included */

#ifdef CATALOG_VARLEN			/* variable-length fields start here */

	pg_ndistinct stxdndistinct; /* ndistinct coefficients (serialized) */
	pg_dependencies stxddependencies;	/* dependencies (serialized) */
	pg_mcv_list stxdmcv;		/* MCV (serialized) */
	pg_statistic stxdexpr[];	/* stats for expressions */

#endif

} FormData_pg_global_temp_statistic_ext_data;

END_CATALOG_STRUCT

DECLARE_TOAST(pg_global_temp_statistic_ext_data, 8090, 8091);

DECLARE_UNIQUE_INDEX_PKEY(pg_global_temp_statistic_ext_data_stxoid_inh_index, 8092, GlobalTempStatisticExtDataStxoidInhIndexId, pg_global_temp_statistic_ext_data, btree(stxoid oid_ops, stxdinherit bool_ops));

MAKE_SYSCACHE(GLOBALTEMPSTATEXTDATASTXOID, pg_global_temp_statistic_ext_data_stxoid_inh_index, 4);

#endif							/* PG_GLOBAL_TEMP_STATISTIC_EXT_DATA_H */
