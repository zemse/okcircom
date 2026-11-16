pragma circom 2.2.3;
bus B$x() { signal a$; }
template T() { input B$x() i; signal output y; y <== i.a$ * 2; }
component main = T();
