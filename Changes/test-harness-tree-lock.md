### Tests

- **The test harness and the model tree share one lock.** They had one each, and every write and read had to take the two in the same order or a test could deadlock. There is no order to get wrong now.
