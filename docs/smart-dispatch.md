# Smart scheduling and dispatch

Apply the smart dispatch migration before deploying the app. New automatic zones start empty. Verify one ZIP in preview before activating in production.

## Before activation

Reconcile Housecall Pro commitments, future recurring visits and time off against this app. Only recorded assignments block employee time. External calendars and recurring occurrences that have yet to generate are invisible. Employees need an active W-2 profile, hourly pay, background clearance, rating of at least 3.9, eligible insurance and service area, and declared weekly shifts. Check Cleaner → Availability. Empty service areas use the existing unrestricted ZIP policy. Avoid publishing overlapping manual inventory for the same employees.

In Online bookings, enter the ZIP and select Use employee shifts. This replaces manual availability for saved homes in the ZIP. The public office-help form remains a manual lead. Return to manual restores earlier windows or manual requests, so check remaining capacity first. Existing assignments stay in place.

## Booking rules

Customers see half-hour starts within 21 days, beginning at the hour two hours after the current Dallas hour. The longest available segment must fit the service and extras. The database rechecks the reviewed duration and employee availability on confirmation. One eligible employee is assigned atomically with the first visit. Existing recurrence generation and offer workflows handle later visits and contractors.

The model allows 15 minutes between stops in the same ZIP. For different ZIPs it uses the app's DFW centroid estimates with 10 minutes for turnover and a 30-minute floor, or 45 minutes for unknown routes. These are planning estimates. Keep the SQL centroids synchronized with the app's ZIP configuration. No live traffic, commute or outside appointments are included.

## Office workflow

In Calendar → Day, expand Available starts by ZIP. Multiple times can represent alternatives for one employee. The dispatch panel ranks eligible staff by estimated incremental wages after unused Monday-to-Sunday guaranteed minutes, then inbound travel allowance and weekly workload. Booked value excludes cancellations. Labor is a partial estimate using on-site wages and recorded contractor payouts, without overtime, employer costs or travel pay.

Select or drag a visit onto an eligible employee, review the confirmation, then check the updated visit. Direct moves cover future unstarted scheduled visits and single direct W-2 assignments. Use existing review flows for client preferences, active offers and crews. Notify affected staff of changes through normal office channels. Dispatch changes are logged. Changing appointment times uses the existing visit workflow.
