pragma circom 2.2.3;
function acc() { return 1; }
template T(m) {
    y acc[m];
}
component main = T(2);
