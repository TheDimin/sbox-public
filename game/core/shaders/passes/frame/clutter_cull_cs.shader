// clutter_cull_cs: a standalone module, the whole shader for Borealis.Vulkan (docs/reference/borealis-standalone-modules.md).
// HEADER: DevShader = true;
// HEADER: Description = "Clutter GPU frustum culling";

#include "sbox/pass.slangh"

Mode( Default );

#include "sbox/system.slangh"
#include "sbox/view.slangh"
#include "sbox/transform.slangh" // TransformBufferData_t

#include "clutter_lod2_density.hlsl"

#if ( PROGRAM == VFX_PROGRAM_CS )
// Matches the public 64-byte GpuInstanceTransform layout, including trailing metadata.
struct ClutterInstanceData
{
	float4 Row0; float4 Row1; float4 Row2;
	float Alpha; uint Tint; uint VertexCacheOffset; uint BlendWeightCount;
};
float ClutterLod2Density < Attribute( "ClutterLod2Density" ); Default( 1.0 ); >;
float4 ClutterLod2DepthLayers < Attribute( "ClutterLod2DepthLayers" ); Default4( 0, 0, 0, 0 ); >;
float3 ClutterModelBoundsCenter < Attribute( "ClutterModelBoundsCenter" ); Default3( 0, 0, 0 ); >;
float4 ClutterLodSwitches < Attribute( "ClutterLodSwitches" ); Default4( 0, 0, 0, 0 ); >;
StructuredBuffer<ClutterInstanceData> AllInstances < Attribute( "AllInstances" ); >;
StructuredBuffer<float4> AllInstanceSpheres < Attribute( "AllInstanceSpheres" ); >;
int InstanceCount < Attribute( "InstanceCount" ); >;
// Selected painted models only. Zero keeps existing unlimited drawing.
float2 ClutterStreamFade < Attribute( "ClutterStreamFade" ); Default2( 0, 0 ); >;
float ClutterDrawDistance < Attribute( "ClutterDrawDistance" ); Default( 0.0 ); >;
int ClutterDrawCameraValid < Attribute( "ClutterDrawCameraValid" ); Default( 0 ); >;
float3 ClutterDrawCameraPosition < Attribute( "ClutterDrawCameraPosition" ); Default3( 0, 0, 0 ); >;

float ClutterModelRadius < Attribute( "ClutterModelRadius" ); >;
float ClutterLodBlendWidth < Attribute( "ClutterLodBlendWidth" ); Default( 0.0 ); >;
float ClutterVertexBoundsLocalMargin < Attribute( "ClutterVertexBoundsLocalMargin" ); Default( 0.0 ); >;
float ClutterVertexBoundsWorldMargin < Attribute( "ClutterVertexBoundsWorldMargin" ); Default( 0.0 ); >;
int ClutterVertexBoundsPerLod < Attribute( "ClutterVertexBoundsPerLod" ); Default( 0 ); >;
float4 ClutterVertexBoundsLocalMargins < Attribute( "ClutterVertexBoundsLocalMargins" ); Default4( 0.0, 0.0, 0.0, 0.0 ); >;
float4 ClutterVertexBoundsWorldMargins < Attribute( "ClutterVertexBoundsWorldMargins" ); Default4( 0.0, 0.0, 0.0, 0.0 ); >;

// Survivors per LOD - each survivor appends its full transform to its bucket.
AppendStructuredBuffer<ClutterInstanceData> VisibleLod0 < Attribute( "VisibleLod0" ); >;
AppendStructuredBuffer<ClutterInstanceData> VisibleLod1 < Attribute( "VisibleLod1" ); >;
AppendStructuredBuffer<ClutterInstanceData> VisibleLod2 < Attribute( "VisibleLod2" ); >;
AppendStructuredBuffer<ClutterInstanceData> VisibleLod3 < Attribute( "VisibleLod3" ); >;

float3 ClutterLodCameraPos     < Attribute( "ClutterLodCameraPos" ); >;
float  ClutterLodTanHalfFov    < Attribute( "ClutterLodTanHalfFov" ); >;
float  ClutterLodViewportWidth < Attribute( "ClutterLodViewportWidth" ); >;
float  ClutterLodOrthoWidth    < Attribute( "ClutterLodOrthoWidth" ); >;
int    ClutterLodCount         < Attribute( "ClutterLodCount" ); >;
StructuredBuffer<float> ClutterLodSwitchDistances < Attribute( "ClutterLodSwitchDistances" ); >;

// Debug: >1 narrows the cull frustum so culling is visible on-screen.
float ClutterFrustumScale < Attribute( "ClutterFrustumScale" ); >;

// The CPU uploads the transpose for column-major mul( M, pos ). Keep the default matrix layout.
float4x4 ClutterWorldToProjection < Attribute( "ClutterWorldToProjection" ); >;

// Bounding-sphere frustum test - cheaper and slightly looser than an 8-corner OBB test.
bool SphereInFrustumMatrix( float3 center, float radius, float4x4 vp )
{
	// The caller supplies the render view or owning main-camera snapshot.

	bool ortho = abs( vp[3].x ) < 1e-5 && abs( vp[3].y ) < 1e-5 && abs( vp[3].z ) < 1e-5;
	float4 keepAll = float4( 0, 0, 0, 1 );

	float frustumScale = max( ClutterFrustumScale, 1e-3 );
	float4 rowX = vp[0] * frustumScale;
	float4 rowY = vp[1] * frustumScale;

	float4 planes[6] =
	{
		vp[3] + rowX, // left
		vp[3] - rowX, // right
		vp[3] + rowY, // bottom
		vp[3] - rowY, // top
		ortho ? keepAll : vp[2],             // near
		ortho ? keepAll : ( vp[3] - vp[2] ), // far
	};

	[unroll]
	for ( int i = 0; i < 6; i++ )
	{
		// Skip normalization for the keepAll plane, whose normal is zero.
		float len = length( planes[i].xyz );
		if ( len < 1e-6 )
			continue;

		float dist = ( dot( planes[i].xyz, center ) + planes[i].w ) / len;
		if ( dist < -radius )
			return false;
	}
	return true;
}

// Matches the native LOD metric: screen coverage of a 0.5-radius sphere, then walk switch distances.
float LodMetric( float3 worldPos )
{
	float dist = length( worldPos - ClutterLodCameraPos );
	float tanHalf = max( ClutterLodTanHalfFov, 1e-5 );
	// Orthographic coverage depends on the view width, not distance from the camera.
	float screen = ClutterLodOrthoWidth > 0.0
		? saturate( 1.0 / ClutterLodOrthoWidth )
		: saturate( 0.5 / max( dist * tanHalf, 1e-5 ) );
	float pixels = screen * ClutterLodViewportWidth;
	float metric = ( pixels > 0.0 ) ? ( 50.0 / pixels ) : 0.0;

	return metric;
}

int ComputeLod( float metric, float scale )
{
	int lod = max( ClutterLodCount - 1, 0 );
	[loop]
	while ( lod > 0 )
	{
		float d = ClutterLodSwitchDistances[lod] * scale;
		if ( d > 0.0 && d < metric )
			break;
		lod--;
	}
	return lod;
}

// At most two adjacent buckets. Each bucket still has at most InstanceCount
// entries, so the existing append-buffer capacities remain sufficient.
int BlendBoundary( float metric, float scale )
{
	if ( ClutterLodBlendWidth <= 0.0 ) return -1;
	for ( int boundary = 1; boundary < min( ClutterLodCount, 4 ); boundary++ )
	{
		float threshold = ClutterLodSwitchDistances[boundary] * scale;
		float width = threshold * ClutterLodBlendWidth;
		if ( boundary > 1 ) width = min( width, (threshold - ClutterLodSwitchDistances[boundary - 1] * scale) * 0.49 );
		if ( boundary + 1 < ClutterLodCount ) width = min( width, (ClutterLodSwitchDistances[boundary + 1] * scale - threshold) * 0.49 );
		if ( threshold > 0 && width > 0 && abs( metric - threshold ) < width ) return boundary;
	}
	return -1;
}

void AppendLod( int lod, ClutterInstanceData t )
{
	switch ( lod )
	{
		case 0: VisibleLod0.Append( t ); break;
		case 1: VisibleLod1.Append( t ); break;
		case 2: VisibleLod2.Append( t ); break;
		default: VisibleLod3.Append( t ); break;
	}
}

#include "clutter_anchor_coverage.hlsl"

[numthreads( 64, 1, 1 )]
[shader( "compute" )] void MainCs( uint3 vThreadId : SV_DispatchThreadID )
{
	uint id = vThreadId.x;
	if ( id >= (uint)InstanceCount )
		return;

	float4 sphere = AllInstanceSpheres[id]; // xyz = world center, w = world radius
	if ( sphere.w < 0.0 ) // Free tile slot.
		return;

	float scale = ( ClutterModelRadius > 1e-6 ) ? ( sphere.w / ClutterModelRadius ) : 1.0;
	// LOD stays on the resting radius. Use that LOD's full deformation envelope.
	float metric = LodMetric( sphere.xyz );
	int boundary = BlendBoundary( metric, scale );
	int lod = boundary > 0 ? boundary - 1 : ComputeLod( metric, scale );
	float localMargin = ClutterVertexBoundsPerLod != 0 ? ClutterVertexBoundsLocalMargins[lod] : ClutterVertexBoundsLocalMargin;
	float worldMargin = ClutterVertexBoundsPerLod != 0 ? ClutterVertexBoundsWorldMargins[lod] : ClutterVertexBoundsWorldMargin;
	if ( boundary > 0 && ClutterVertexBoundsPerLod != 0 )
	{
		localMargin = max( localMargin, ClutterVertexBoundsLocalMargins[boundary] );
		worldMargin = max( worldMargin, ClutterVertexBoundsWorldMargins[boundary] );
	}
	float cullRadius = sphere.w + localMargin * scale + worldMargin;
	if ( !SphereInFrustumMatrix( sphere.xyz, cullRadius, ClutterWorldToProjection ) )
		return;

	// Remove the full wind-expanded sphere before transform fetch and native draw-list append.
	// Use the owning main-camera snapshot in every pass, including light views.
	if ( ClutterDrawDistance > 0.0 && ClutterDrawCameraValid != 0
		&& length( sphere.xyz - ClutterDrawCameraPosition ) - cullRadius >= ClutterDrawDistance )
		return;

	// Only the full transform is fetched once an instance survives.

	ClutterInstanceData transform = AllInstances[id];
	// Use the root camera in shadow views too. Painted and volume layers have no fade band.
	if ( ClutterStreamFade.y > ClutterStreamFade.x )
	{
		float distanceXY = length( float2( transform.Row0.w, transform.Row1.w ) - ClutterLodCameraPos.xy );
		if ( distanceXY >= ClutterStreamFade.y ) return;
		transform.Alpha *= saturate( (ClutterStreamFade.y - distanceXY) / (ClutterStreamFade.y - ClutterStreamFade.x) );
	}
	if ( ClutterAnchorCoverageEnabled == 1 && lod == 2 && boundary < 0 )
	{
		transform.Alpha *= ClutterAnchorCoverage( id, transform );
		if ( transform.Alpha <= 0.0 ) return;
	}
	if ( ClutterAnchorCoverageEnabled == 0 && ClutterLod2Density < 1.0 && lod == 2 && boundary < 0
		&& ClutterLod2Coverage( float3x4( transform.Row0, transform.Row1, transform.Row2 ),
			ClutterModelBoundsCenter, ClutterLodCameraPos, ClutterLodTanHalfFov,
			ClutterLodViewportWidth, ClutterLodOrthoWidth, ClutterLodSwitches,
			ClutterLodBlendWidth, ClutterLodCount, ClutterLod2Density, ClutterLod2DepthLayers ) <= 0.0 )
		return;
	AppendLod( lod, transform );
	if ( boundary > 0 ) AppendLod( boundary, transform );
}
#endif // CS
