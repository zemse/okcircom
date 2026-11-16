pragma circom 2.2.3;
bus y() { signal s; }
template T(m) {
    var acc;
    y acc[m];
}
component main = T(2);
