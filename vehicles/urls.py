from django.urls import path

from .views import (
    BulkVehicleDocumentUploadView,
    VehicleDetailView,
    VehicleDocumentListCreateView,
    VehicleListCreateView,
    vehicle_types,
)

urlpatterns = [
    path("", VehicleListCreateView.as_view(), name="vehicle-list-create"),
    path("types/", vehicle_types, name="vehicle-types"),
    path("<int:pk>/", VehicleDetailView.as_view(), name="vehicle-detail"),
    path("<int:vehicle_id>/documents/", VehicleDocumentListCreateView.as_view(), name="vehicle-documents"),
    path(
        "<int:vehicle_id>/documents/bulk-upload/",
        BulkVehicleDocumentUploadView.as_view(),
        name="vehicle-documents-bulk-upload",
    ),
]