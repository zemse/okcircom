pragma circom 2.2.3;
bus T() { y acc; signal acc; }
template M() { T t; }
component main = M();
