# Online booking pilot

Keep the public Housecall Pro link in place until the office signs off on a complete visit. Apply migration 20261214181316 in a separate preview database before deploying the app there. Keep preview messages and Stripe in test mode. Run scripts/verify-migrations.sh only against a disposable database.

## Office workflow

1. Check the schedule, travel time and cleaner availability. Set aside staffing for the entire window, including travel. Count each cleaner or team only once across ZIPs and overlapping windows. The app does not reserve individual employees when you publish.
2. Open Management → Online bookings at /admin/bookings. Enter a ZIP, Dallas start time, longest clean in minutes and total capacity. For example, capacity 2 with one reservation leaves one opening. Saving the same total again does not add openings. Close stops new reservations without canceling visits.
3. The first publication for a ZIP restricts saved-home self-service there to published starts. When all sell out, the ZIP stays closed. Other ZIPs retain manual requests. The public office-help form continues to go to Leads. Never use the manual request path to promise a cleaner.
4. Open the visit from Online bookings. Review matching, assign if necessary, check the actual appointment and confirm coverage for subsequent recurring visits. Only the first visit consumes an opening. After a cancellation or reschedule, verify the schedule before increasing total capacity to release another opening.
5. Check completion in Visit review. Verify price, issue one invoice, reconcile payment and check the customer receipt. Keep one system responsible for the visit, reminders and billing.

## Acceptance before switching traffic

- From /book, select service and frequency, register or sign in, and verify the saved home's rooms and exact price. The service and frequency hint expires after 30 minutes in the same browser. No address, amount or card information is stored in that hint.
- Book the last opening from two different homes. Verify one receipt, one visit and no second recurring plan. Reopen the receipt and check that it creates no duplicates.
- Check dispatch and the assigned cleaner's view. Verify the confirmation and reminder with a consenting test recipient, including the existing messaging rules for short-notice visits. Verify cancellations and rescheduling.
- Add a card with Stripe test credentials. Check that canceling setup preserves the visit. Verify payment after invoicing, receipt, duplicate webhook handling and refund. Check automatic payment consent separately.
- Reconcile future Housecall Pro appointments and recurring plans before switching any links. If coverage fails, close openings, retain booked visits and use the office workflow. Reverting the app alone leaves the database enforcing existing published windows.
