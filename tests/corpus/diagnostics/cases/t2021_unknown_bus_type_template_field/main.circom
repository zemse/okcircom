pragma circom 2.2.3;
template acc() { }
template T(m) {
    y acc[m];
}
component main = T(2);
